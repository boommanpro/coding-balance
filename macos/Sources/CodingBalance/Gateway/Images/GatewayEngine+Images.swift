import Foundation

// MARK: - 生图的执行
//
// 这里负责「怎么发」：用适配器把统一请求翻成原生请求，经调度器选账户，再走与对话相同的上游会话发出去。
// 账户选择、转移、冷却、凭据都复用对话那一套，适配器和服务层都不碰这些。

extension GatewayEngine {
    enum ImageOutcome {
        case success(result: ImageResult, request: ImageRequest, spec: ImageModelSpec, account: String)
        /// status 是要回给客户端的状态码，message 已脱敏
        case failure(status: Int, message: String, retryAfter: Date?)
    }

    enum Collected {
        case response(status: Int, headers: [(String, String)], body: Data, firstByteMs: Int?)
        case network(String)
        case tooLarge
        case cancelled
    }

    /// 单次上游响应的上限：4K 多张图的 base64 也在这个量级以内
    static let imageBodyLimit = 256 * 1024 * 1024
    private static let catalogBodyLimit = 16 * 1024 * 1024

    // MARK: 供应商与目录

    /// 已登记适配器且有生图端点的供应商：有账户的排在前面，顺序同「账户」页。routable 表示有可调度的账户
    func imageProviders() async -> [(provider: ProviderKind, routable: Bool)] {
        let (accounts, endpoints) = await MainActor.run { (context?.accounts ?? [], context?.imageEndpoints ?? [:]) }
        let adapters = ImageAdapters.active(endpoints: endpoints)
        var order: [ProviderKind] = []
        for account in accounts where adapters[account.provider] != nil && !order.contains(account.provider) {
            order.append(account.provider)
        }
        for provider in adapters.keys.sorted(by: { $0.rawValue < $1.rawValue }) where !order.contains(provider) {
            order.append(provider)
        }
        return order.map { provider in
            (provider, accounts.contains { $0.provider == provider && $0.participatesInRouting && !$0.isDisabled })
        }
    }

    /// 合并后的图片模型目录。各家的目录经适配器翻译，缓存 5 分钟；force 为 true 时忽略缓存
    func imageCatalog(force: Bool = false, providers: [(provider: ProviderKind, routable: Bool)]? = nil) async -> [ImageModelSpec] {
        let endpoints = await MainActor.run { context?.imageEndpoints ?? [:] }
        let adapters = ImageAdapters.active(endpoints: endpoints)
        var result: [ImageModelSpec] = []
        let entries: [(provider: ProviderKind, routable: Bool)]
        if let providers {
            entries = providers
        } else {
            entries = await imageProviders()
        }
        for entry in entries {
            guard let adapter = adapters[entry.provider] else { continue }
            var specs: [ImageModelSpec]
            if !force, let cached = imageService.cachedSpecs(for: entry.provider) {
                specs = cached
            } else {
                specs = await loadImageCatalog(provider: entry.provider, adapter: adapter)
                // 拉不到时留空，不覆盖上一次成功的缓存
                if !specs.isEmpty { imageService.store(specs, for: entry.provider) }
                specs = imageService.cachedSpecs(for: entry.provider) ?? specs
            }
            result += specs
        }
        return result
    }

    private func loadImageCatalog(provider: ProviderKind, adapter: ImageProviderAdapter) async -> [ImageModelSpec] {
        let endpoints = await MainActor.run { context?.imageEndpoints ?? [:] }
        guard let base = endpoints[provider] else { return [] }
        if let path = adapter.catalogPath {
            guard let data = await fetchCatalog(path, base: base, provider: provider) else { return [] }
            // 附加清单（比如 Venice 的编辑模型目录）拉不到不影响主目录，只是先不知道哪些模型能带引用图
            var extras: [String: Data] = [:]
            for extra in adapter.extraCatalogPaths {
                if let data = await fetchCatalog(extra, base: base, provider: provider) { extras[extra] = data }
            }
            return adapter.modelSpecs(fromCatalog: data, extraCatalogs: extras)
        }
        // 没有目录接口的供应商：用应用自己的模型目录
        let infos = await MainActor.run { () -> [ModelInfo] in
            guard let context else { return [] }
            return context.accounts.filter { $0.provider == provider }.flatMap { context.imageModelInfos(for: $0.id) }
        }
        return adapter.modelSpecs(fromModels: infos)
    }

    /// 拉一份模型目录。目录接口是公开的；带上凭据只是为了与这个账户看到的一致
    private func fetchCatalog(_ path: String, base: URL, provider: ProviderKind) async -> Data? {
        guard let url = URL(string: base.absoluteString + path) else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let secret = await firstSecret(for: provider) {
            request.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization")
        }
        if case .response(let status, _, let body, _) = await collect(request, provider: provider, limit: Self.catalogBodyLimit),
           (200..<300).contains(status) {
            return body
        }
        return nil
    }

    private func firstSecret(for provider: ProviderKind) async -> String? {
        let accounts = await MainActor.run { context?.accounts ?? [] }
        return accounts.first { $0.provider == provider && $0.participatesInRouting && !$0.isDisabled }?.inferenceSecret
    }

    // MARK: 执行

    /// 执行一次生图：定位模型、校验、选账户、经适配器发到上游、解析。记录照常进入请求日志
    func generateImage(_ raw: ImageRequest, client: String, clientKeyID: UUID?) async -> ImageOutcome {
        let started = Date()
        var record = RequestRecord(client: client, proto: .openai, model: raw.model ?? "", stream: false, kind: .image)
        record.clientKeyID = clientKeyID
        defer {
            record.totalMs = Self.elapsed(since: started)
            eventSink(.finished(record))
            log("生图请求完成 client=\(record.client) model=\(record.model) attempts=\(record.attempts.count) "
                + "status=\(record.status.map(String.init) ?? "-") \(record.totalMs)ms"
                + (record.error.map { " error=\($0)" } ?? ""))
        }
        func fail(_ status: Int, _ message: String, retryAfter: Date? = nil) -> ImageOutcome {
            record.error = message
            return .failure(status: status, message: message, retryAfter: retryAfter)
        }

        let providers = await imageProviders()
        let catalog = await imageCatalog(providers: providers)
        // 不指定模型时的默认选择只在有可调度账户的供应商里找，免得落到一家根本发不出去的模型上
        let routable = catalog.filter { entry in providers.contains { $0.provider == entry.provider && $0.routable } }
        guard let spec = ImageService.resolve(raw.model, in: routable.isEmpty ? catalog : routable) else {
            return fail(400, raw.model.map { "未知模型：\($0)。可用的模型见 /v1/images/models" } ?? "没有可用的图片模型")
        }
        record.provider = spec.provider
        record.model = spec.ref
        let request: ImageRequest
        do {
            request = try ImageService.normalize(raw, spec: spec)
        } catch {
            return fail(400, error.localizedDescription)
        }

        let endpoints = await MainActor.run { context?.imageEndpoints ?? [:] }
        guard let adapter = ImageAdapters.active(endpoints: endpoints)[spec.provider], let base = endpoints[spec.provider] else {
            return fail(503, "\(spec.provider.displayName) 没有配置生图端点")
        }
        let native: NativeImageRequest
        do {
            native = try adapter.upstreamRequest(request, model: spec)
        } catch let error as ImageAdapterError {
            // 引用图带得不对是请求本身的问题；适配器与供应商对不上才是网关故障
            if case .providerMismatch = error { return fail(500, error.localizedDescription) }
            return fail(400, error.localizedDescription)
        } catch {
            return fail(500, error.localizedDescription)
        }

        // 选账户：与对话同一个调度器，只是把端点换成生图端点
        let route = ResolvedRoute(proto: .openai, provider: spec.provider, upstreamPath: native.path)
        var snapshot = await snapshot()
        snapshot.endpoints[spec.provider] = [.openai: base]
        let plan = await router.plan(route: route, model: spec.model, sessionKey: nil, snapshot: snapshot)
        let settings = await router.currentSettings()
        let candidates: [GatewayRouter.Candidate]
        switch plan {
        case .unavailable(_, let message, let retryAfter):
            return fail(503, message, retryAfter: retryAfter)
        case .routed(_, _, let list):
            candidates = list
        }
        guard let url = URL(string: base.absoluteString + native.path) else {
            return fail(500, "无法构造上游地址")
        }

        var remaining = candidates
        while let candidate = remaining.first {
            remaining.removeFirst()
            let attemptStarted = Date()
            var upstream = URLRequest(url: url)
            upstream.httpMethod = "POST"
            upstream.httpBody = native.body
            upstream.setValue(native.contentType, forHTTPHeaderField: "Content-Type")
            upstream.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            upstream.setValue("Bearer \(candidate.secret)", forHTTPHeaderField: "Authorization")

            func note(_ status: Int?, _ note: String?) {
                record.attempts.append(RequestAttempt(accountID: candidate.account.id, account: candidate.account.shortLabel,
                                                      status: status, elapsedMs: Self.elapsed(since: attemptStarted), note: note))
            }

            switch await collect(upstream, provider: spec.provider, limit: Self.imageBodyLimit) {
            case .response(let status, let headers, let body, let firstByteMs) where status < 400:
                do {
                    // 多图编辑这类接口成功时直接回图片文件，其余是包着 base64 的 JSON
                    let result: ImageResult
                    if native.binaryResponse {
                        result = try adapter.parseBinaryResponse(body, headers: headers)
                    } else {
                        var parsed = try adapter.parseResponse(body)
                        if parsed.images.isEmpty, !parsed.remoteURLs.isEmpty {
                            parsed.images = try await download(parsed.remoteURLs, provider: spec.provider)
                        }
                        result = parsed
                    }
                    guard !result.images.isEmpty else { throw ImageAdapterError.invalidResponse("响应里没有图片") }
                    note(status, nil)
                    record.ttftMs = firstByteMs
                    await router.noteSuccess(accountID: candidate.account.id, model: spec.model, sessionKey: nil)
                    return .success(result: result, request: request, spec: spec, account: candidate.account.shortLabel)
                } catch {
                    note(nil, "响应无法识别")
                    return fail(502, "Coding Balance：\(error.localizedDescription)")
                }

            case .response(let status, _, let body, _):
                let text = String(decoding: body.prefix(4096), as: UTF8.self)
                // 图片通常单独计费：余额不足不冷却账户
                let decision = await router.noteFailure(accountID: candidate.account.id, model: spec.model, sessionKey: nil,
                                                        status: status, text: text,
                                                        balance: snapshot.balances[candidate.account.id],
                                                        balanceCooldown: false)
                note(status, decision.reason)
                log("生图上游返回 \(status)：\(candidate.account.shortLabel) \(decision.reason ?? "")"
                    + (decision.retry && !remaining.isEmpty ? "，转移到 \(remaining[0].account.shortLabel)" : ""))
                if settings.autoFallback, decision.retry, !remaining.isEmpty { continue }
                return fail(status, Self.errorSummary(status: status, text: text, secret: candidate.secret))

            case .network(let description):
                let decision = await router.noteFailure(accountID: candidate.account.id, model: spec.model, sessionKey: nil,
                                                        status: nil, text: nil,
                                                        balance: snapshot.balances[candidate.account.id])
                note(nil, decision.reason)
                log("生图连不上上游：\(candidate.account.shortLabel) \(description)")
                if settings.autoFallback, !remaining.isEmpty { continue }
                return fail(502, "Coding Balance：上游连接失败（\(description)）")

            case .tooLarge:
                note(nil, "响应过大")
                return fail(502, "上游响应超过大小上限")
            case .cancelled:
                note(nil, nil)
                record.cancelled = true
                return fail(499, "请求被取消")
            }
        }
        return fail(503, "没有可用的账户")
    }

    // MARK: 内部

    /// 发一个请求并把响应整体读完。与 forward 用同一个上游会话，只是不做流式转发
    func collect(_ request: URLRequest, provider: ProviderKind, limit: Int) async -> Collected {
        guard let session = sessions[provider] else { return .network("没有可用的上游会话") }
        let started = Date()
        let stream = UpstreamStream()
        var status = 0
        var headers: [(String, String)] = []
        var body = Data()
        var firstByteMs: Int?
        var overflow = false
        do {
            for try await event in stream.events(for: request, session: session, delegate: delegate) {
                switch event {
                case .head(let response):
                    status = response.statusCode
                    headers = ForwardRules.responseHeaders(response, connectionTokens: [])
                    firstByteMs = Self.elapsed(since: started)
                case .body(let data):
                    if body.count + data.count > limit {
                        overflow = true
                    } else {
                        body.append(data)
                    }
                }
                if overflow {
                    stream.cancel()
                    return .tooLarge
                }
            }
        } catch {
            stream.cancel()
            if Task.isCancelled { return .cancelled }
            return .network(Self.describe(error))
        }
        if Task.isCancelled {
            stream.cancel()
            return .cancelled
        }
        return .response(status: status, headers: headers, body: body, firstByteMs: firstByteMs)
    }

    /// 上游只给了图片地址时下载内容。走这家供应商的代理配置
    private func download(_ urls: [URL], provider: ProviderKind) async throws -> [Data] {
        let proxy = await MainActor.run { context?.upstreamProxyURL }
        let session = downloadSession(for: provider, proxy: provider == .venice ? proxy : nil)
        var result: [Data] = []
        for url in urls {
            let (data, response) = try await session.data(from: url)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode), !data.isEmpty else {
                throw ImageAdapterError.invalidResponse("图片下载失败（HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)）")
            }
            result.append(data)
        }
        return result
    }

    private func downloadSession(for provider: ProviderKind, proxy: String?) -> URLSession {
        imageDownloadLock.lock()
        defer { imageDownloadLock.unlock() }
        if let session = imageDownloadSessions[provider] { return session }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 120
        config.urlCache = nil
        NetworkProxy.apply(proxy, to: config)
        let session = URLSession(configuration: config)
        imageDownloadSessions[provider] = session
        return session
    }
}
