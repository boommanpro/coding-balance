import Foundation

// MARK: - 网关自己发起的对话请求
//
// 工作台的「优化提示词」要在网关内部调一次对话模型。对外的转发（GatewayEngine.handle）是边收边写给客户端的，
// 而这里的调用方要的是一段完整的 JSON，所以单独走一遍：选账户、转移、冷却、记账都与外部请求相同，
// 只是不经过网络写回，也不校验客户端 Key（调用方已经校验过）

extension GatewayEngine {
    /// 一次内部对话补全的结果：上游返回的完整 JSON（2xx）
    struct ChatCompletion {
        var body: Data
        var usage: TokenUsage?
        /// 不带供应商前缀的模型名
        var model: String
        var provider: ProviderKind
    }

    enum ChatFailure: Error {
        /// 没有可调度的账户
        case unavailable(String, retryAfter: Date?)
        /// 上游拒绝了请求。message 已脱敏
        case upstream(status: Int, message: String)
        /// 连不上上游，或上游的响应用不了
        case network(String)
        /// 等了 chatTimeout 还没拿到完整响应
        case timeout
        case cancelled
    }

    /// 一个可以拿来改写提示词的对话模型
    struct ChatModel: Equatable {
        /// 「供应商/模型」。原样传给 completeChat 就锁定这一家
        var ref: String
        var info: ModelInfo
        var provider: ProviderKind
    }

    /// 内部对话请求的等待上限：改写一条提示词通常几秒到几十秒，会先推理一阵的模型要长一些
    static let chatTimeout: TimeInterval = 180
    private static let chatBodyLimit = 8 * 1024 * 1024

    // MARK: 模型

    /// 可调度账户已知的文本模型里，名字在 names 里的那些，按 names 的顺序排：第一个就是默认模型。
    /// 同一个名字在几家供应商都有时各算一个；同一家有多个账户只算一次
    func chatModels(named names: [String]) async -> [ChatModel] {
        guard let context, !names.isEmpty else { return [] }
        let wanted = names.map { $0.lowercased() }
        let accounts = await MainActor.run { context.accounts.filter { $0.participatesInRouting && !$0.isDisabled } }
        var found: [String: [(info: ModelInfo, provider: ProviderKind)]] = [:]
        for account in accounts {
            let infos = await MainActor.run { context.modelInfos(for: account.id) }
            // 模态为空的都按文本算：方舟的模型目录不带模态
            for info in infos where info.modality == nil || info.modality == .text {
                let name = info.name.lowercased()
                guard wanted.contains(name), !(found[name] ?? []).contains(where: { $0.provider == account.provider }) else { continue }
                found[name, default: []].append((info, account.provider))
            }
        }
        return wanted.flatMap { name in
            (found[name] ?? []).map { ChatModel(ref: "\($0.provider.rawValue)/\($0.info.name)", info: $0.info, provider: $0.provider) }
        }
    }

    // MARK: 执行

    /// 非流式地补全一次对话。body 是 OpenAI 形状的请求体；model 可以带「供应商/」前缀来锁定供应商。
    /// 请求照常进入请求日志与用量统计，client 是发起它的客户端 Key 的名字
    func completeChat(_ body: Data, model rawModel: String, client: String, clientKeyID: UUID?) async -> Result<ChatCompletion, ChatFailure> {
        let started = Date()
        var model = rawModel
        var forcedProvider: ProviderKind?
        if let forced = ModelRouting.providerPrefix(of: model) {
            forcedProvider = forced.provider
            model = forced.model
        }
        let route = ResolvedRoute(proto: .openai, provider: forcedProvider, upstreamPath: "/chat/completions")
        var record = RequestRecord(client: client, proto: .openai, model: model, stream: false)
        record.clientKeyID = clientKeyID
        defer {
            record.totalMs = Self.elapsed(since: started)
            eventSink(.finished(record))
            log("内部对话完成 client=\(record.client) model=\(record.model) attempts=\(record.attempts.count) "
                + "status=\(record.status.map(String.init) ?? "-") \(record.totalMs)ms"
                + (record.error.map { " error=\($0)" } ?? ""))
        }
        func fail(_ failure: ChatFailure) -> Result<ChatCompletion, ChatFailure> {
            switch failure {
            case .unavailable(let message, _), .upstream(_, let message), .network(let message): record.error = message
            case .timeout: record.error = "上游响应超时"
            case .cancelled: record.cancelled = true
            }
            return .failure(failure)
        }

        let snapshot = await snapshot()
        let settings = await router.currentSettings()
        let routed: ProviderKind
        let upstreamBody: Data
        let url: URL
        let candidates: [GatewayRouter.Candidate]
        switch await router.plan(route: route, model: model, sessionKey: nil, snapshot: snapshot) {
        case .unavailable(let provider, let message, let retryAfter):
            record.provider = provider
            return fail(.unavailable(Self.chatUnavailableText(provider: provider, message: message, retryAfter: retryAfter),
                                     retryAfter: retryAfter))
        case .routed(let provider, let upstreamBase, let list):
            record.provider = provider
            routed = provider
            candidates = list
            guard let target = RouteResolver.upstreamURL(base: upstreamBase, path: route.upstreamPath, query: nil) else {
                return fail(.network("无法构造上游地址"))
            }
            url = target
            upstreamBody = Self.chatTuning(body, provider: provider)
        }

        var remaining = candidates
        while let candidate = remaining.first {
            remaining.removeFirst()
            let attemptStarted = Date()
            var upstream = URLRequest(url: url)
            upstream.httpMethod = "POST"
            upstream.httpBody = upstreamBody
            upstream.setValue("application/json", forHTTPHeaderField: "Content-Type")
            upstream.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            upstream.setValue("Bearer \(candidate.secret)", forHTTPHeaderField: "Authorization")

            func note(_ status: Int?, _ note: String?) {
                record.attempts.append(RequestAttempt(accountID: candidate.account.id, account: candidate.account.shortLabel,
                                                      status: status, elapsedMs: Self.elapsed(since: attemptStarted), note: note))
            }

            let collected = await collectWithinTimeout(upstream, provider: routed)
            if Task.isCancelled {
                note(nil, nil)
                return fail(.cancelled)
            }
            guard let collected else {
                note(nil, "响应超时")
                return fail(.timeout)
            }
            switch collected {
            case .cancelled:
                note(nil, nil)
                return fail(.cancelled)
            case .tooLarge:
                note(nil, "响应过大")
                return fail(.network("上游响应超过大小上限"))
            case .network(let description):
                let decision = await router.noteFailure(accountID: candidate.account.id, model: model, sessionKey: nil,
                                                        status: nil, text: nil,
                                                        balance: snapshot.balances[candidate.account.id])
                note(nil, decision.reason)
                log("内部对话连不上上游：\(candidate.account.shortLabel) \(description)")
                if settings.autoFallback, !remaining.isEmpty { continue }
                return fail(.network(description))

            case .response(let status, _, let response, _) where status >= 400:
                let text = String(decoding: response.prefix(4096), as: UTF8.self)
                let decision = await router.noteFailure(accountID: candidate.account.id, model: model, sessionKey: nil,
                                                        status: status, text: text,
                                                        balance: snapshot.balances[candidate.account.id])
                note(status, decision.reason)
                if status == 429 {
                    await MainActor.run { context?.refreshBalance(for: candidate.account.id) }
                }
                log("内部对话上游返回 \(status)：\(candidate.account.shortLabel) \(decision.reason ?? "")"
                    + (decision.retry && !remaining.isEmpty ? "，转移到 \(remaining[0].account.shortLabel)" : ""))
                if settings.autoFallback, decision.retry, !remaining.isEmpty { continue }
                return fail(.upstream(status: status, message: Self.errorSummary(status: status, text: text, secret: candidate.secret)))

            case .response(let status, _, let response, _):
                note(status, nil)
                await router.noteSuccess(accountID: candidate.account.id, model: model, sessionKey: nil)
                var extractor = UsageExtractor(contentType: "application/json", style: .openAI)
                extractor.feed(response)
                record.usage = extractor.finish()
                return .success(ChatCompletion(body: response, usage: record.usage, model: model, provider: routed))
            }
        }
        return fail(.unavailable(Self.chatUnavailableText(provider: nil, message: "没有可用的账户", retryAfter: nil), retryAfter: nil))
    }

    /// 「全部不可用」时给调用方看的说明
    private static func chatUnavailableText(provider: ProviderKind?, message: String, retryAfter: Date?) -> String {
        var text = "Coding Balance：\(provider?.displayName ?? "网关")\(message)"
        if let retryAfter {
            let formatter = DateFormatter()
            formatter.dateFormat = "HH:mm"
            text += "，最早 \(formatter.string(from: retryAfter)) 恢复"
        }
        return text
    }

    // MARK: 内部

    /// 发一个请求并把响应整体读完，最多等 chatTimeout 秒。返回 nil 表示超时
    private func collectWithinTimeout(_ request: URLRequest, provider: ProviderKind) async -> Collected? {
        await withTaskGroup(of: Collected?.self) { group in
            group.addTask { await self.collect(request, provider: provider, limit: Self.chatBodyLimit) }
            group.addTask {
                try? await Task.sleep(for: .seconds(Self.chatTimeout))
                return nil
            }
            // 两个子任务谁先到算谁：请求先回来就取消计时，计时先到就取消请求
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    /// 供应商自己的开关，按需加进请求体。这家默认会注入它自己的系统提示词、也可能联网搜索，
    /// 都会干扰「只输出改写结果」；思考内容让它直接去掉
    private static func chatTuning(_ body: Data, provider: ProviderKind) -> Data {
        guard provider == .venice,
              var object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return body }
        object["venice_parameters"] = ["enable_web_search": "off", "include_venice_system_prompt": false,
                                       "strip_thinking_response": true, "disable_thinking": true]
        return (try? JSONSerialization.data(withJSONObject: object)) ?? body
    }
}
