import Foundation

/// 网关上的生图入口。这一层只做协议转换和文件读写，不出现任何一家供应商的字段：
///
///   GET  /、/assets/…、/docs/…              工作台静态页（公开）。只有 / 这一份文档里带着工作台专用 Key
///   GET  /thumbs/<文件名>                    提示词库的缩略图（公开，随应用打包）
///   GET  /library/thumbs|originals/<文件名>  应用里更新的提示词库的缩略图、看过的原图（公开）
///   GET  /images/<文件名>                    已生成的图片（公开，文件名是随机 UUID）
///   GET  /api/config                        端口、图片目录等非敏感信息（公开）
///   POST /v1/images/generations             OpenAI Images 形状的统一接口
///   GET  /v1/images/models                  合并后的图片模型目录
///   /api/images/models|generate|history     工作台后端，也是 curl 兜底
///   /api/images/prompts…                    提示词库：全量、搜索、详情、收藏、增删、更新、取原图
///   /api/images/refine…                     提示词的二次优化：可选的方向与模型、按方向改写
///   POST /mcp                               MCP（Streamable HTTP，无状态，JSON 响应）
///
/// 需要客户端 Key 的路径由 GatewayEngine 校验后把 Key 传进来
final class ImageRoutes: @unchecked Sendable {
    typealias ClientKey = (id: UUID, name: String)

    private unowned let engine: GatewayEngine
    private let service: ImageService
    private let webRoot: URL?

    init(engine: GatewayEngine, service: ImageService, webRoot: URL?) {
        self.engine = engine
        self.service = service
        self.webRoot = webRoot?.standardizedFileURL
    }

    static let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
    /// 工作台 index.html 里工作台专用 Key 的占位符
    static let keyPlaceholder = "__CB_CLIENT_KEY__"
    /// 工作台根目录下按名字取的文件
    private static let staticAssets: Set<String> = ["/index.html", "/favicon.svg", "/favicon.ico"]
    /// 提示词库缩略图的目录（相对工作台根目录）
    private static let thumbsPrefix = "/thumbs/"
    /// 工作台的脚本与样式。文件名带内容摘要，不含 Key，原样返回
    private static let assetsPrefix = "/assets/"
    private static let libraryPrefix = "/library/"
    private static let imageExtensions: [String: String] = ["png": "image/png", "jpg": "image/jpeg",
                                                            "jpeg": "image/jpeg", "webp": "image/webp"]

    private var gatewayBase: String { "http://127.0.0.1:\(engine.listenPort ?? 0)" }

    // MARK: 路径归属

    /// 这个路径是否归生图入口管
    func owns(_ path: String) -> Bool {
        Self.isOwnedPath(path)
    }

    static func isOwnedPath(_ path: String) -> Bool {
        path == "/" || staticAssets.contains(path) || path.hasPrefix("/docs/") || path.hasPrefix("/images/")
            || path.hasPrefix(thumbsPrefix) || path.hasPrefix(assetsPrefix) || path.hasPrefix(libraryPrefix)
            || path == "/api/config" || path == "/mcp" || path.hasPrefix("/api/images")
            || path == "/v1/images/generations" || path == "/v1/images/models"
    }

    /// 不需要客户端 Key 的请求：静态页、已生成的图片、公开信息，以及对 /mcp 的 GET / DELETE（只回 405）
    func isPublic(_ request: HTTPRequest) -> Bool {
        let path = request.head.path
        if path == "/mcp" { return request.head.method != "POST" }
        if path == "/api/config" { return request.head.method == "GET" }
        return !path.hasPrefix("/api/images") && !path.hasPrefix("/v1/")
    }

    func handle(_ request: HTTPRequest, writer: HTTPResponseWriter, key: ClientKey?) async -> Bool {
        let path = request.head.path
        let method = request.head.method
        switch path {
        case "/api/config":
            guard method == "GET" else { return await sendError(writer, status: 405, type: "invalid_request_error", message: "只支持 GET") }
            return await sendJSON(configObject(), status: 200, writer: writer)
        case "/mcp":
            return await handleMCP(request, writer: writer, key: key)
        case "/v1/images/generations":
            guard method == "POST" else { return await sendError(writer, status: 405, type: "invalid_request_error", message: "只支持 POST") }
            return await handleGenerate(request, writer: writer, key: key, openAI: true)
        case "/v1/images/models":
            guard method == "GET" else { return await sendError(writer, status: 405, type: "invalid_request_error", message: "只支持 GET") }
            return await sendJSON(openAIModelsObject(), status: 200, writer: writer)
        case let p where p.hasPrefix("/api/images"):
            return await handleLocalAPI(request, writer: writer, key: key)
        default:
            return await handleStatic(request, writer: writer)
        }
    }

    // MARK: 静态页与图片

    private func handleStatic(_ request: HTTPRequest, writer: HTTPResponseWriter) async -> Bool {
        let path = request.head.path
        guard request.head.method == "GET" || request.head.method == "HEAD" else {
            return await sendError(writer, status: 405, type: "invalid_request_error", message: "只支持 GET")
        }
        let headOnly = request.head.method == "HEAD"
        if path.hasPrefix("/images/") {
            let name = String(path.dropFirst("/images/".count))
            let ext = name.split(separator: ".").last.map { $0.lowercased() } ?? ""
            guard Self.isSafeName(name), let type = Self.imageExtensions[ext] else {
                return await sendText("Not Found", status: 404, writer: writer)
            }
            let url = service.imagesDirectory.appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: url.path) else {
                return await sendText("Not Found", status: 404, writer: writer)
            }
            // 文件名是随机 UUID，内容不会再变，可以让浏览器长期缓存
            return await sendFile(url, contentType: type, cache: "public, max-age=31536000, immutable",
                                  headOnly: headOnly, writer: writer)
        }
        if path.hasPrefix(Self.libraryPrefix) {
            return await sendLibraryFile(path, headOnly: headOnly, writer: writer)
        }
        guard let file = staticFile(for: path) else {
            return await sendText("Not Found", status: 404, writer: writer)
        }
        // 工作台文档里带上工作台专用 Key，页面不用让用户填写。只注入这一份文档：
        // 别的网页读不到 HTML，却可以用 <script src> 读走任何能当脚本解析的文件
        if file.url.deletingLastPathComponent() == webRoot, file.url.lastPathComponent == "index.html" {
            return await sendWorkbenchDocument(file.url, headOnly: headOnly, writer: writer)
        }
        // 提示词库的缩略图随应用打包、内容不会变，地址上还带着库的摘要；脚本与样式的文件名带内容摘要：都可以让浏览器长期缓存
        let cache = path.hasPrefix(Self.thumbsPrefix) || path.hasPrefix(Self.assetsPrefix) ? "public, max-age=31536000, immutable" : "no-cache"
        return await sendFile(file.url, contentType: file.type, cache: cache, headOnly: headOnly, writer: writer)
    }

    /// 应用里更新的提示词库的图片：/library/thumbs/<id>.jpg 与 /library/originals/<id>.<扩展名>。
    /// 原图是从各处取回来的内容，只按图片的类型、带 nosniff 发回去，别的文件、别的类型都不给
    private func sendLibraryFile(_ path: String, headOnly: Bool, writer: HTTPResponseWriter) async -> Bool {
        let thumbs = path.hasPrefix(ImagePromptLibraryBuilder.thumbsPrefix)
        let originals = path.hasPrefix(ImagePromptLibraryBuilder.originalsPrefix)
        let prefix = thumbs ? ImagePromptLibraryBuilder.thumbsPrefix : ImagePromptLibraryBuilder.originalsPrefix
        let name = String(path.dropFirst(prefix.count))
        let ext = name.split(separator: ".").last.map { $0.lowercased() } ?? ""
        let directory = service.promptLibraryDirectory.appendingPathComponent(thumbs ? "thumbs" : "originals", isDirectory: true)
        let url = directory.appendingPathComponent(name).standardizedFileURL
        var isDirectory: ObjCBool = false
        guard thumbs || originals, Self.isSafeName(name), let type = Self.imageExtensions[ext], url.path.hasPrefix(directory.path + "/"),
              FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            return await sendText("Not Found", status: 404, writer: writer)
        }
        // 缩略图的地址带着库的摘要，库一变地址就变：可以长期缓存。原图按地址缓存一天
        let cache = thumbs ? "public, max-age=31536000, immutable" : "public, max-age=86400"
        return await sendFile(url, contentType: type, cache: cache, headOnly: headOnly, writer: writer)
    }

    /// index.html 里的占位符换成工作台专用 Key。专用 Key 被停用或删除时换成空串，页面会提示怎么恢复
    private func sendWorkbenchDocument(_ url: URL, headOnly: Bool, writer: HTTPResponseWriter) async -> Bool {
        guard let html = try? String(contentsOf: url, encoding: .utf8) else {
            return await sendText("Not Found", status: 404, writer: writer)
        }
        let token = engine.workbenchToken ?? ""
        let document = html.replacingOccurrences(of: Self.keyPlaceholder, with: token)
        return await send(Data(document.utf8), status: 200,
                          headers: [("Content-Type", "text/html; charset=utf-8"), ("Cache-Control", "no-store"),
                                    ("X-Content-Type-Options", "nosniff"), ("Referrer-Policy", "no-referrer")],
                          headOnly: headOnly, writer: writer)
    }

    private func staticFile(for path: String) -> (url: URL, type: String)? {
        guard let webRoot else { return nil }
        var relative = path == "/" ? "index.html" : String(path.dropFirst())
        if relative.hasSuffix("/") { relative += "index.html" }
        let decoded = relative.removingPercentEncoding ?? relative
        guard !decoded.isEmpty, !decoded.contains(".."), !decoded.contains("\0"), !decoded.hasPrefix("/") else { return nil }
        let url = webRoot.appendingPathComponent(decoded).standardizedFileURL
        guard url.path.hasPrefix(webRoot.path + "/"), FileManager.default.fileExists(atPath: url.path) else { return nil }
        return (url, Self.contentType(url.pathExtension))
    }

    /// 已生成图片的文件名：只允许字母数字和 . _ -，不能有路径分隔符
    static func isSafeName(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 128 && name.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || "._-".unicodeScalars.contains($0) }
    }

    private static func contentType(_ ext: String) -> String {
        switch ext.lowercased() {
        case "html": return "text/html; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "js": return "text/javascript; charset=utf-8"
        case "json": return "application/json; charset=utf-8"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "webp": return "image/webp"
        case "svg": return "image/svg+xml"
        case "ico": return "image/x-icon"
        case "woff2": return "font/woff2"
        default: return "application/octet-stream"
        }
    }

    // MARK: 生图

    private struct GenerationFailure: Error {
        var status: Int
        var message: String
        var retryAfter: Date?
    }

    /// 校验、发送、落盘、记入历史，返回历史记录（含图片内容）
    private func generate(_ raw: ImageRequest, key: ClientKey?) async -> Result<(item: ImageHistoryItem, images: [Data]), GenerationFailure> {
        switch await engine.generateImage(raw, client: key?.name ?? "", clientKeyID: key?.id) {
        case .failure(let status, let message, let retryAfter):
            return .failure(GenerationFailure(status: status, message: message, retryAfter: retryAfter))
        case .success(let result, let request, let spec, let account):
            do {
                let item = try service.record(result, request: request, spec: spec, account: account, client: key?.name ?? "")
                return .success((item, result.images))
            } catch {
                return .failure(GenerationFailure(status: 500, message: "图片写入磁盘失败：\(error.localizedDescription)", retryAfter: nil))
            }
        }
    }

    private func parseGenerateBody(_ request: HTTPRequest) -> Result<(request: ImageRequest, json: [String: Any]), GenerationFailure> {
        guard let json = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any] else {
            return .failure(GenerationFailure(status: 400, message: "请求体不是 JSON 对象", retryAfter: nil))
        }
        do {
            return .success((try ImageRequest(json: json), json))
        } catch {
            return .failure(GenerationFailure(status: 400, message: error.localizedDescription, retryAfter: nil))
        }
    }

    /// POST /v1/images/generations：OpenAI Images 形状。默认回 url（与 OpenAI 一致），response_format=b64_json 回内容。
    /// 工作台后端（/api/images/generate）可带 "async": true：先记一条「生成中」的历史马上返回，生成在后台继续
    private func handleGenerate(_ request: HTTPRequest, writer: HTTPResponseWriter, key: ClientKey?, openAI: Bool) async -> Bool {
        let raw: ImageRequest
        let json: [String: Any]
        switch parseGenerateBody(request) {
        case .failure(let failure): return await sendFailure(failure, writer: writer)
        case .success(let parsed):
            raw = parsed.request
            json = parsed.json
        }
        // 异步提交只给工作台后端；OpenAI 形状与 MCP 保持同步语义
        if !openAI, json["async"] as? Bool == true {
            return await handleAsyncGenerate(raw, key: key, writer: writer)
        }
        switch await generate(raw, key: key) {
        case .failure(let failure):
            return await sendFailure(failure, writer: writer)
        case .success(let (item, images)):
            guard openAI else {
                // 工作台后端与 curl 兜底：直接回历史记录，字段与 /api/images/history 里的一致
                var object = Self.encode(item) as? [String: Any] ?? [:]
                object["request_id"] = item.id
                return await sendJSON(object, status: 200, writer: writer)
            }
            // OpenAI 形状：默认回 url（与 OpenAI 一致），response_format=b64_json 回内容
            let inline = raw.responseFormat == "b64_json"
            let data = images.indices.map { index -> [String: Any] in
                guard !inline, index < item.images.count else { return ["b64_json": images[index].base64EncodedString()] }
                return ["url": gatewayBase + item.images[index]]
            }
            let object: [String: Any] = [
                "created": Int(item.time.timeIntervalSince1970),
                "data": data,
                "coding_balance": [
                    "id": item.id,
                    "provider": item.provider,
                    "account": item.account,
                    "model": item.model,
                    "files": item.files,
                ] as [String: Any],
            ]
            return await sendJSON(object, status: 200, writer: writer)
        }
    }

    /// 异步提交：先记一条「生成中」的历史记录马上回出去（字段与 /api/images/history 里的一致），
    /// 生成在后台继续；结束时这条记录补上图片与真实的模型，或标成失败。工作台轮询历史就能看到进度，
    /// 不用再等整个上游生成（30-90 秒）才能发下一单
    private func handleAsyncGenerate(_ raw: ImageRequest, key: ClientKey?, writer: HTTPResponseWriter) async -> Bool {
        let item = service.beginGeneration(request: raw, client: key?.name ?? "")
        let id = item.id
        let client = key?.name ?? ""
        let clientKeyID = key?.id
        Task {
            switch await engine.generateImage(raw, client: client, clientKeyID: clientKeyID) {
            case .failure(_, let message, _):
                service.failGeneration(id: id, message: message)
            case .success(let result, let request, let spec, let account):
                do {
                    // 记录在后台生成期间被删掉了：completeGeneration 清掉文件并返回 nil，不用再做什么
                    _ = try service.completeGeneration(id: id, result: result, request: request,
                                                       spec: spec, account: account)
                } catch {
                    service.failGeneration(id: id, message: "图片写入磁盘失败：\(error.localizedDescription)")
                }
            }
        }
        var object = Self.encode(item) as? [String: Any] ?? [:]
        object["request_id"] = item.id
        return await sendJSON(object, status: 200, writer: writer)
    }

    // MARK: 模型目录

    /// 能力描述的 JSON：尺寸对象里补上 mode（tiered / aspect / pixel / freeform），方便界面判断
    static func jsonObject(for spec: ImageModelSpec) -> [String: Any] {
        var object = Self.encode(spec) as? [String: Any] ?? [:]
        // 便于界面直接使用的两个展示字段
        object["ref"] = spec.ref
        object["providerName"] = spec.provider.displayName
        if let sizing = object["sizing"] as? [String: Any] {
            var flattened: [String: Any] = ["mode": spec.sizing.mode]
            // Swift 把带关联值的枚举编成 {"tiered": {…}}，这里摊平成 {"mode": "tiered", "aspects": …}
            if let payload = sizing[spec.sizing.mode] as? [String: Any] {
                for (key, value) in payload { flattened[key] = value }
            }
            object["sizing"] = flattened
        }
        return object
    }

    private func openAIModelsObject() async -> [String: Any] {
        let catalog = await engine.imageCatalog()
        let data = catalog.map { spec -> [String: Any] in
            ["id": spec.ref, "object": "model", "owned_by": spec.provider.rawValue, "image": Self.jsonObject(for: spec)]
        }
        return ["object": "list", "data": data]
    }

    private func modelsObject() async -> [String: Any] {
        let providers = await engine.imageProviders().map { entry -> [String: Any] in
            ["provider": entry.provider.rawValue, "displayName": entry.provider.displayName, "routable": entry.routable]
        }
        return ["models": await engine.imageCatalog().map(Self.jsonObject(for:)), "providers": providers]
    }

    // MARK: 工作台后端

    private func handleLocalAPI(_ request: HTTPRequest, writer: HTTPResponseWriter, key: ClientKey?) async -> Bool {
        let path = request.head.path
        let method = request.head.method
        let rest = String(path.dropFirst("/api/images".count))

        func notFound() async -> Bool {
            await sendError(writer, status: 404, type: "invalid_request_error", message: "接口不存在：\(path)")
        }

        switch (rest, method) {
        case ("/models", "GET"):
            return await sendJSON(modelsObject(), status: 200, writer: writer)
        case ("/generate", "POST"):
            return await handleGenerate(request, writer: writer, key: key, openAI: false)
        case ("/history", "GET"):
            return await sendJSON(["items": Self.encode(service.history())], status: 200, writer: writer)
        case ("/prompts", "GET"):
            return await sendJSON(promptLibraryObject(), status: 200, writer: writer)
        case ("/prompts/search", "GET"):
            let hits = service.searchPrompts(Self.searchQuery(in: request.head.query))
            return await sendJSON(["items": hits.map { Self.searchHitObject($0.item, snippet: $0.snippet) }],
                                  status: 200, writer: writer)
        case ("/prompts", "POST"):
            guard let json = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any] else {
                return await sendError(writer, status: 400, type: "invalid_request_error", message: "请求体不是 JSON 对象")
            }
            let item = service.addPrompt(title: json["title"] as? String ?? "", prompt: json["prompt"] as? String ?? "",
                                         negative: json["negative"] as? String,
                                         tags: (json["tags"] as? [Any])?.compactMap { $0 as? String } ?? [])
            guard !item.title.isEmpty, !item.prompt.isEmpty else {
                return await sendError(writer, status: 400, type: "invalid_request_error", message: "title 与 prompt 必填")
            }
            return await sendJSON(Self.encode(item), status: 200, writer: writer)
        case ("/prompts/update", "GET"):
            return await sendJSON(Self.encode(service.promptUpdateStatus()), status: 200, writer: writer)
        case ("/prompts/update", "POST"):
            // 已经在更新时不动它，把当前的进度回出去
            return await sendJSON(Self.encode(service.updatePromptLibrary()), status: 200, writer: writer)
        case ("/refine/options", "GET"):
            return await sendJSON(await refineOptionsObject(), status: 200, writer: writer)
        case ("/refine", "POST"):
            switch await refine(body: request.body, key: key) {
            case .failure(let failure): return await sendFailure(failure, writer: writer)
            case .success(let refined): return await sendJSON(refineObject(refined), status: 200, writer: writer)
            }
        default:
            if rest.hasPrefix("/history/"), method == "DELETE" {
                let id = String(rest.dropFirst("/history/".count))
                guard service.deleteHistory(id: id) else {
                    return await sendError(writer, status: 404, type: "invalid_request_error", message: "记录不存在")
                }
                return await sendJSON(["ok": true], status: 200, writer: writer)
            }
            if rest.hasPrefix("/prompts/"), method == "DELETE" {
                let id = String(rest.dropFirst("/prompts/".count))
                guard service.deletePrompt(id: id) else {
                    return await sendError(writer, status: 404, type: "invalid_request_error", message: "仅支持删除自己添加的提示词")
                }
                return await sendJSON(["ok": true, "favorites": service.favorites().sorted()], status: 200, writer: writer)
            }
            if rest.hasPrefix("/prompts/"), rest.hasSuffix("/favorite"), method == "POST" {
                return await handleFavorite(id: String(rest.dropFirst("/prompts/".count).dropLast("/favorite".count)),
                                            body: request.body, writer: writer)
            }
            if rest.hasPrefix("/prompts/"), rest.hasSuffix("/original"), method == "POST" {
                return await handleOriginal(id: String(rest.dropFirst("/prompts/".count).dropLast("/original".count)), writer: writer)
            }
            if rest.hasPrefix("/prompts/"), method == "GET" {
                // 一条提示词的详情：全文、相似提示词、这类画面的写法指南
                let id = String(rest.dropFirst("/prompts/".count)).removingPercentEncoding ?? String(rest.dropFirst("/prompts/".count))
                guard let detail = service.promptDetail(id: id) else {
                    return await sendError(writer, status: 404, type: "invalid_request_error", message: "提示词不存在")
                }
                return await sendJSON(promptDetailObject(detail), status: 200, writer: writer)
            }
            return await notFound()
        }
    }

    /// POST /api/images/prompts/<id>/original：取一条提示词的原图，回站内地址 { url, width, height }。
    /// 第一次看时网关去来源取回并缓存，之后直接给。库里没有这一条回 404，取不回来回 502
    private func handleOriginal(id: String, writer: HTTPResponseWriter) async -> Bool {
        let decoded = id.removingPercentEncoding ?? id
        switch await service.promptOriginal(id: decoded) {
        case .failure(let error):
            var missing = false
            if case .promptNotFound? = error as? ImagePromptUpdater.Failure { missing = true }
            let status = missing ? 404 : 502
            return await sendError(writer, status: status, type: "invalid_request_error", message: error.localizedDescription)
        case .success(let original):
            return await sendJSON(["url": original.url, "width": original.width, "height": original.height], status: 200, writer: writer)
        }
    }

    /// 收藏或取消收藏。请求体 { "on": true | false }；不写 on 就取反
    private func handleFavorite(id: String, body: Data, writer: HTTPResponseWriter) async -> Bool {
        let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        let on = (json?["on"] as? NSNumber)?.boolValue ?? !service.favorites().contains(id)
        guard service.setFavorite(id: id, on: on) else {
            return await sendError(writer, status: 404, type: "invalid_request_error", message: "提示词不存在")
        }
        return await sendJSON(["id": id, "on": on, "favorites": service.favorites().sorted()], status: 200, writer: writer)
    }

    // MARK: 提示词优化

    /// 一次优化的结果：改写后的提示词，加上用了哪个模型、花了多少
    private struct Refined {
        var output: PromptRefine.Output
        /// 实际承接的「供应商/模型」
        var model: String
        var direction: String
        var ms: Int
        /// 这次的花费：上游报的，没有就按登记的单价估；都算不出时为 nil
        var cost: (amount: Double, currency: String)?
    }

    /// 可选的优化方向与对话模型。模型只有指定的那两个，按指定的顺序排；价格是每百万 tokens 的单价
    private func refineOptionsObject() async -> [String: Any] {
        let models = await engine.chatModels(named: PromptRefine.models)
        var object: [String: Any] = [
            "directions": PromptRefine.directions.map {
                ["id": $0.id, "name": $0.name, "hint": $0.hint, "noteLabel": $0.noteLabel, "noteRequired": $0.noteRequired,
                 "noteLimit": $0.noteLimit]
            },
            "models": models.map { Self.jsonObject(for: $0) },
            "default": models.first?.ref ?? "",
        ]
        // 两个模型都不在账户的目录里：直接告诉界面缺什么，免得只看到一个空下拉
        if models.isEmpty {
            object["unavailable"] = "提示词优化只用 \(PromptRefine.models.joined(separator: " 与 "))，可调度账户的模型目录里没有它们。" +
                "请确认至少有一家供应商配置了推理凭据、打开了调度，并刷新了模型目录"
        }
        return object
    }

    static func jsonObject(for model: GatewayEngine.ChatModel) -> [String: Any] {
        var object: [String: Any] = [
            "ref": model.ref, "name": model.info.name, "provider": model.provider.rawValue,
            "providerName": model.provider.displayName,
            "codingPlan": model.info.isCodingPlan, "currency": model.info.priceCurrency.rawValue,
        ]
        // 没有登记价格的模型不带这两个字段
        if let priceIn = model.info.priceIn { object["priceIn"] = priceIn }
        if let priceOut = model.info.priceOut { object["priceOut"] = priceOut }
        return object
    }

    private func refineObject(_ refined: Refined) -> [String: Any] {
        var usage: [String: Any] = [:]
        if let input = refined.output.inputTokens { usage["input"] = input }
        if let output = refined.output.outputTokens { usage["output"] = output }
        var object: [String: Any] = [
            "prompt": refined.output.prompt,
            "model": refined.model,
            "direction": refined.direction,
            "ms": refined.ms,
            "usage": usage,
        ]
        if let cost = refined.cost {
            object["cost"] = ["amount": cost.amount, "currency": cost.currency]
        }
        return object
    }

    /// 请求体 { prompt, direction, note?, model? }
    private func refine(body: Data, key: ClientKey?) async -> Result<Refined, GenerationFailure> {
        guard let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
            return .failure(GenerationFailure(status: 400, message: "请求体不是 JSON 对象", retryAfter: nil))
        }
        return await refine(json, key: key)
    }

    /// POST /api/images/refine 与 MCP 的 image_prompt_refine 共用：校验、改写、取结果
    private func refine(_ json: [String: Any], key: ClientKey?) async -> Result<Refined, GenerationFailure> {
        let request: PromptRefine.Request
        do {
            request = try PromptRefine.request(prompt: json["prompt"] as? String, directionID: json["direction"] as? String,
                                               note: json["note"] as? String, model: json["model"] as? String)
        } catch {
            return .failure(GenerationFailure(status: 400, message: error.localizedDescription, retryAfter: nil))
        }
        // 模型只能从指定的几个里挑，还要是账户能调的。不指定就用排在前面的那个
        let models = await engine.chatModels(named: PromptRefine.models)
        let chosen: GatewayEngine.ChatModel
        if let wanted = request.model?.lowercased() {
            guard let found = models.first(where: { $0.ref.lowercased() == wanted || $0.info.name.lowercased() == wanted }) else {
                return .failure(GenerationFailure(status: 400,
                                                  message: "不支持的模型：\(request.model ?? "")。提示词优化只用 \(PromptRefine.models.joined(separator: " 与 "))",
                                                  retryAfter: nil))
            }
            chosen = found
        } else if let first = models.first {
            chosen = first
        } else {
            return .failure(GenerationFailure(status: 503,
                                               message: "没有可用的对话模型：提示词优化只用 \(PromptRefine.models.joined(separator: " 与 "))，可调度账户的模型目录里没有它们。" +
                                                   "请确认网关已开启、至少有一家供应商配置了推理凭据并打开了调度，模型目录刷新后再试",
                                               retryAfter: nil))
        }

        let started = Date()
        let client = key?.name ?? ""
        let clientKeyID = key?.id
        // 这次请求给的输出上限；0 表示没给（模型只接受默认值时的那次重试）
        var limit = PromptRefine.maxCompletionTokens(prompt: request.prompt, note: request.note)
        guard let body = try? PromptRefine.body(request, model: chosen.info.name) else {
            return .failure(GenerationFailure(status: 500, message: "无法构造对话请求", retryAfter: nil))
        }
        var completion = await engine.completeChat(body, model: chosen.ref, client: client, clientKeyID: clientKeyID)
        // 个别模型只接受温度与输出上限的默认值。被拒的请求不计费，去掉这两项再来一次
        if case .failure(.upstream(400, _)) = completion,
           let relaxed = try? PromptRefine.body(request, model: chosen.info.name, strict: false) {
            limit = 0
            completion = await engine.completeChat(relaxed, model: chosen.ref, client: client, clientKeyID: clientKeyID)
        }
        // 输出顶到了上限：新提示词被截断，不能用。放宽上限再来一次；多花的这一次换来的是完整的结果
        var cutOff = false
        if case .success(let chat) = completion, PromptRefine.isTruncated(chat.body, limit: limit), limit > 0 {
            let wider = PromptRefine.widerLimit(limit)
            if let widerBody = try? PromptRefine.body(request, model: chosen.info.name, outputLimit: wider) {
                limit = wider
                completion = await engine.completeChat(widerBody, model: chosen.ref, client: client, clientKeyID: clientKeyID)
                // 放宽后的上限上游不收：根子还是输出太长，按截断来说
                if case .failure(.upstream(400, _)) = completion { cutOff = true }
            }
        }
        switch completion {
        case .failure(let failure):
            return cutOff ? .failure(Self.truncatedFailure) : .failure(Self.refineFailure(failure))
        case .success(let chat):
            if PromptRefine.isTruncated(chat.body, limit: limit) { return .failure(Self.truncatedFailure) }
            guard let output = PromptRefine.parse(chat.body, original: request.prompt) else {
                return .failure(GenerationFailure(status: 502, message: "Coding Balance：模型没有返回改写结果，请换一个模型再试", retryAfter: nil))
            }
            var cost: (Double, String)?
            if let amount = output.costUSD {
                cost = (amount, "usd")
            } else if let input = output.inputTokens, let produced = output.outputTokens,
                      let priceIn = chosen.info.priceIn, let priceOut = chosen.info.priceOut {
                cost = ((Double(input) * priceIn + Double(produced) * priceOut) / 1_000_000, chosen.info.priceCurrency.rawValue)
            }
            return .success(Refined(output: output, model: "\(chat.provider.rawValue)/\(chat.model)", direction: request.direction.id,
                                    ms: GatewayEngine.elapsed(since: started), cost: cost))
        }
    }

    /// 放宽上限后输出还是被截断：这条提示词用这个模型改不完
    private static var truncatedFailure: GenerationFailure {
        GenerationFailure(status: 502,
                          message: "Coding Balance：模型的输出达到了长度上限，新提示词被截断，这次不能用。换一个模型再试，或把参考提示词缩短一些",
                          retryAfter: nil)
    }

    /// 内部对话的失败换算成回给客户端的状态码与说明。
    /// 工作台把自己收到的 401 当成「工作台专用 Key 失效」，所以上游拒绝账户凭据不能原样透传，换成 502 说明原因
    private static func refineFailure(_ failure: GatewayEngine.ChatFailure) -> GenerationFailure {
        switch failure {
        case .unavailable(let message, let retryAfter):
            return GenerationFailure(status: 503, message: message, retryAfter: retryAfter)
        case .upstream(let status, let message):
            // 400、404、429、402 这些说的是请求本身、模型、限流与余额，照常交给调用方
            if (400..<500).contains(status), ![401, 403].contains(status) {
                return GenerationFailure(status: status, message: message, retryAfter: nil)
            }
            let reason = [401, 403].contains(status) ? "上游没有接受账户凭据，请到「账户」页检查这家的 Key" : "上游出错"
            return GenerationFailure(status: 502, message: "Coding Balance：\(reason)（\(message)）", retryAfter: nil)
        case .network(let description):
            return GenerationFailure(status: 502, message: "Coding Balance：上游连接失败（\(description)）", retryAfter: nil)
        case .timeout:
            return GenerationFailure(status: 504,
                                     message: "Coding Balance：模型超过 \(Int(GatewayEngine.chatTimeout)) 秒没有返回，请换一个模型或稍后再试",
                                     retryAfter: nil)
        case .cancelled:
            return GenerationFailure(status: 499, message: "请求被取消", retryAfter: nil)
        }
    }

    /// 提示词库全量。条目带着完整提示词，工作台一次取回后在本地筛
    private func promptLibraryObject() -> [String: Any] {
        let library = service.promptLibrary()
        return [
            "categories": Self.encode(library.categories),
            "negativeCommon": library.negativeCommon,
            "sources": Self.encode(library.sources),
            "templates": Self.encode(library.templates),
            "items": Self.encode(library.items),
            "favorites": service.favorites().sorted(),
            // 缩略图的地址带上它：库更新后地址跟着变，浏览器不会继续用旧图
            "digest": library.digest ?? "",
            // 这一份是什么时候导入的；随应用打包的那份没有这个时间
            "importedAt": library.importedAt ?? "",
        ] as [String: Any]
    }

    private func promptDetailObject(_ detail: (item: ImagePrompt, similar: [ImagePrompt], templates: [ImagePromptTemplate])) -> [String: Any] {
        var object = Self.encode(detail.item) as? [String: Any] ?? [:]
        object["similar"] = detail.similar.map { Self.searchHitObject($0, snippet: ImagePromptSearch.snippet($0.prompt, around: nil)) }
        object["templates"] = Self.encode(detail.templates)
        return object
    }

    /// image_prompt_search 的结果：每条够判断要不要点开，不带全文。缩略图给完整地址，本地工具可以直接取
    private func promptSearchObject(_ hits: [ImagePromptSearch.Hit]) -> [String: Any] {
        let library = service.promptLibrary()
        var categories: [String: String] = [:]
        for category in library.categories { categories[category.id] = category.name }
        let items: [[String: Any]] = hits.map { hit in
            var object = Self.searchHitObject(hit.item, snippet: hit.snippet)
            object["categoryName"] = categories[hit.item.category] ?? hit.item.category
            if let image = hit.item.image { object["image"] = thumbURL(image, digest: library.digest) }
            return object
        }
        return ["categories": categories, "items": items]
    }

    private func promptGetObject(_ detail: (item: ImagePrompt, similar: [ImagePrompt], templates: [ImagePromptTemplate])) -> [String: Any] {
        var object = promptDetailObject(detail)
        if let image = detail.item.image { object["image"] = thumbURL(image, digest: service.promptLibrary().digest) }
        return object
    }

    private func thumbURL(_ path: String, digest: String?) -> String {
        gatewayBase + path + (digest.map { "?v=\($0)" } ?? "")
    }

    /// 搜索结果里的一条：够判断要不要点开，不带全文
    private static func searchHitObject(_ item: ImagePrompt, snippet: String) -> [String: Any] {
        var object = Self.encode(item) as? [String: Any] ?? [:]
        object.removeValue(forKey: "prompt")
        object["snippet"] = snippet
        object["length"] = item.prompt.count
        return object
    }

    /// GET 参数里的检索条件：q（关键词）、category、source、favorites、limit
    static func searchQuery(in query: String?) -> ImagePromptSearch.Query {
        var result = ImagePromptSearch.Query()
        for (name, value) in queryParameters(query) {
            switch name {
            case "q", "query": result.text = value
            case "category": result.category = value.isEmpty ? nil : value
            case "source": result.source = value.isEmpty ? nil : value
            case "favorites": result.favoritesOnly = ["1", "true", "yes"].contains(value.lowercased())
            case "limit": result.limit = ImageRequest.positiveInt(value) ?? result.limit
            default: break
            }
        }
        return result
    }

    /// 查询串拆成键值，键与值都做 percent-decoding；同一个键出现多次取最后一个
    static func queryParameters(_ query: String?) -> [(name: String, value: String)] {
        guard let query, !query.isEmpty else { return [] }
        return query.split(separator: "&").compactMap { pair in
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            guard let name = parts.first?.removingPercentEncoding, !name.isEmpty else { return nil }
            return (name, parts.count > 1 ? (parts[1].replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? parts[1]) : "")
        }
    }

    private func configObject() async -> [String: Any] {
        let proxy = await MainActor.run { engine.context?.upstreamProxyURL ?? "" }
        return [
            "app": "coding-balance",
            "version": Self.appVersion,
            "port": engine.listenPort ?? 0,
            "gatewayBase": gatewayBase,
            "dataDir": service.dataDirectory.path,
            "imagesDir": service.imagesDirectory.path,
            "proxy": proxy,
            "mcpEndpoint": gatewayBase + "/mcp",
            "providers": await engine.imageProviders().map { entry -> [String: Any] in
                ["provider": entry.provider.rawValue, "displayName": entry.provider.displayName, "routable": entry.routable]
            },
        ]
    }

    // MARK: MCP

    /// 无状态的 Streamable HTTP：每个 POST 是一条或一批 JSON-RPC 消息，直接回 JSON（不发 SSE）。
    /// 通知（没有 id 的消息）不回内容
    private func handleMCP(_ request: HTTPRequest, writer: HTTPResponseWriter, key: ClientKey?) async -> Bool {
        guard request.head.method == "POST" else {
            return await sendText("MCP 只支持 POST", status: 405, headers: [("Allow", "POST")], writer: writer)
        }
        guard let key else {
            return await sendError(writer, status: 401, type: "invalid_request_error", message: "需要客户端 Key")
        }
        guard let body = try? JSONSerialization.jsonObject(with: request.body) else {
            return await sendJSON(rpcError(code: -32700, message: "Parse error", id: NSNull()), status: 200, writer: writer)
        }
        let batch = body is [Any]
        let messages = (body as? [Any]) ?? [body]
        var responses: [Any] = []
        for message in messages {
            guard let object = message as? [String: Any] else {
                responses.append(rpcError(code: -32600, message: "Invalid Request", id: NSNull()))
                continue
            }
            // 通知没有 id，不需要回
            guard let id = object["id"] else { continue }
            guard let method = object["method"] as? String else {
                responses.append(rpcError(code: -32600, message: "Invalid Request：缺少 method", id: id))
                continue
            }
            let params = object["params"] as? [String: Any] ?? [:]
            switch method {
            case "initialize":
                responses.append(rpcResult(id: id, [
                    "protocolVersion": params["protocolVersion"] as? String ?? "2025-06-18",
                    "capabilities": ["tools": ["listChanged": false]],
                    "serverInfo": ["name": "coding-balance", "version": Self.appVersion],
                    "instructions": "image_generate 生成图片并保存到本地，超过 20 秒未完成会返回 task_id，用 get_image_result 继续等待；带 images 时按参考图生成或改图。写提示词之前先用 image_prompt_search 找同类案例、image_prompt_get 取全文与写法指南；写好后可以用 image_prompt_refine 按指定方向做二次优化（看中了某个案例的写法时，用 embed 方向套用它的风格、换成自己的内容）。image_models 查看可用模型；不传 model 用推荐的默认模型",
                ]))
            case "ping":
                responses.append(rpcResult(id: id, [:]))
            case "tools/list":
                responses.append(rpcResult(id: id, ["tools": Self.toolDefinitions]))
            case "tools/call":
                let (result, isError) = await callTool(name: params["name"] as? String ?? "",
                                                       args: params["arguments"] as? [String: Any] ?? [:], key: key)
                responses.append(rpcResult(id: id, isError ? ["content": result, "isError": true] : ["content": result]))
            default:
                // 其他通知（如 notifications/initialized）走到这里时已经因为没有 id 被跳过；剩下的是未知方法
                responses.append(rpcError(code: -32601, message: "Method not found: \(method)", id: id))
            }
        }
        if responses.isEmpty {
            do {
                try await writer.respond(status: 202, headers: [], framing: .contentLength(0))
                try await writer.finish()
                return true
            } catch {
                writer.abort()
                return false
            }
        }
        return await sendJSON(batch ? responses : responses[0], status: 200, writer: writer)
    }

    // MARK: MCP 工具

    /// image_generate 转入后台的任务。生图上游一般要 30-90 秒，超过 MCP 工具调用的等待上限，
    /// 所以先回 task_id，客户端用 get_image_result 继续等；任务结果会缓存一会儿，回传丢失可以重取
    private struct ActiveJob {
        let result: JobBox
        var delivered: (content: [[String: Any]], isError: Bool)?
        var finishedAt: Date?
    }

    /// 后台生成结果的落点：生成任务写一次，轮询方反复读
    private final class JobBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Result<(item: ImageHistoryItem, images: [Data]), GenerationFailure>?
        func finish(_ value: Result<(item: ImageHistoryItem, images: [Data]), GenerationFailure>) {
            lock.lock()
            stored = value
            lock.unlock()
        }
        var value: Result<(item: ImageHistoryItem, images: [Data]), GenerationFailure>? {
            lock.lock()
            defer { lock.unlock() }
            return stored
        }
    }

    private let jobsLock = NSLock()
    private var jobs: [String: ActiveJob] = [:]

    /// 清理已完成超过 15 分钟的任务，防止字典无限增长（调用方需已持有 jobsLock）
    private func purgeStaleJobsLocked() {
        let cutoff = Date().addingTimeInterval(-15 * 60)
        jobs = jobs.filter { $0.value.finishedAt == nil || $0.value.finishedAt! > cutoff }
    }

    /// 等一个后台生成最多 seconds 秒；超时返回 nil，生成本身不受影响继续跑
    private static func waitFor(_ box: JobBox, seconds: Double) async -> Result<(item: ImageHistoryItem, images: [Data]), GenerationFailure>? {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if let value = box.value { return value }
            if Task.isCancelled { return nil }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        return box.value
    }

    /// 把生成结果（成功或失败）组装成工具回传内容
    private func imageResponse(_ settled: Result<(item: ImageHistoryItem, images: [Data]), GenerationFailure>,
                               inline: Bool) -> ([[String: Any]], Bool) {
        switch settled {
        case .failure(let failure):
            return ([text("生成失败：\(failure.message)")], true)
        case .success(let (item, images)):
            var lines = ["已生成 \(images.count) 张图片："]
            for file in item.files { lines.append("  本地文件: \(file)") }
            let detail = [item.aspectRatio, item.resolution, item.quality, item.format].compactMap { $0 }.joined(separator: " ")
            lines.append("模型: \(item.model)" + (detail.isEmpty ? "" : " | 参数: \(detail)"))
            var content: [[String: Any]] = [text(lines.joined(separator: "\n"))]
            if inline {
                for image in images {
                    // 大图压成限额内的预览，避免整条工具结果被客户端的 5MB 图片上限拒掉
                    let preview = InlinePreview.data(image, format: item.format)
                    content.append(["type": "image", "data": preview.data.base64EncodedString(),
                                    "mimeType": preview.mimeType])
                }
            }
            return (content, false)
        }
    }

    private static func property(_ type: String, _ description: String) -> [String: Any] {
        ["type": type, "description": description]
    }

    private static func strings(_ description: String) -> [String: Any] {
        ["type": "array", "items": ["type": "string"], "description": description]
    }

    /// 引用图参数的说明。HTTP 接口与 MCP 的参数名一致
    private static let referencesDescription = "引用图（可选，模型支持时生效，带上后按图生图或改图处理）：每项可以是本地图片的绝对路径、base64 或 data URL，也可以是 http(s) 地址。最多能带几张见 image_models 返回的 references.limit"

    /// 工具清单。名字和参数都不带供应商字样；供应商特有的东西走 params
    static let toolDefinitions: [[String: Any]] = [
        ["name": "image_generate",
         "description": "生成图片并保存到本地，返回文件绝对路径。上游一般要 30-90 秒：默认最多等 20 秒，还没完成就返回 task_id，请改用 get_image_result 继续等待，不要重复提交（会重复扣费）。模型与各自支持的参数见 image_models；不传 model 用推荐的默认模型。带 images 时按参考图生成或改图。写提示词之前可以先用 image_prompt_search 找同类案例。",
         "inputSchema": ["type": "object", "properties": [
            "prompt": property("string", "画面描述（必填）"),
            "model": property("string", "模型，可写「供应商/模型」；不填用推荐默认模型。可用模型见 image_models"),
            "images": strings(referencesDescription),
            "image": property("string", "只带一张引用图时的简写，写法同 images 的每一项"),
            "negative_prompt": property("string", "负面提示词（模型支持时生效）"),
            "aspect_ratio": property("string", "宽高比，如 16:9、1:1；带引用图且模型支持时可以写 auto，沿用首张图的宽高比"),
            "resolution": property("string", "分辨率档位，如 1K、2K、4K（按模型支持）"),
            "width": property("integer", "像素宽（像素尺寸模式的模型用）"),
            "height": property("integer", "像素高"),
            "quality": property("string", "质量档位，如 low、medium、high（按模型支持）"),
            "format": ["type": "string", "description": "输出格式", "enum": ["png", "jpeg", "webp"]],
            "seed": property("integer", "随机种子（模型支持时）"),
            "n": property("integer", "一次生成的张数，默认 1"),
            "params": property("object", "供应商特有的参数，原样交给上游。可用的键见 image_models 返回的 passthroughParams"),
            "save_dir": property("string", "另存的目录（绝对路径）；不填存默认图片目录"),
            "return_inline": property("boolean", "是否在响应里内联返回图片内容，默认 false"),
            "wait_seconds": property("integer", "同步等待的秒数（5-25，默认 20），超时转后台任务并返回 task_id"),
         ], "required": ["prompt"]]],
        ["name": "get_image_result",
         "description": "继续等待一次生图任务并返回结果（task_id 来自 image_generate）。每次调用最多再等 25 秒，还没完成会提示稍后再调；结果只返回一次内容摘要，图片以文件路径为准。",
         "inputSchema": ["type": "object", "properties": [
            "task_id": property("string", "image_generate 返回的任务 id"),
         ], "required": ["task_id"]]],
        ["name": "image_models",
         "description": "列出可用的图片模型：所属供应商、尺寸能力、质量档位、能不能带引用图（references）、是否支持负面提示词与种子、价格",
         "inputSchema": ["type": "object", "properties": [
            "provider": property("string", "只看某一家。取值见 image_config 返回的 providers"),
         ]]],
        ["name": "image_prompt_search",
         "description": "在提示词库里找提示词：内置 awesome-gpt-image-2 的五百多个案例（带预览图）与应用自带的精选预设。写生图提示词之前先搜同类案例，再用 image_prompt_get 取全文、相似案例与写法指南，在现成的写法上改。",
         "inputSchema": ["type": "object", "properties": [
            "query": property("string", "关键词，中英文都可以，多个词用空格分开（都要命中）。匹配标题、提示词正文、标签与分类，如「海报」「infographic」「logo」"),
            "category": property("string", "只看某个分类，取值见返回的 categories"),
            "favorites": property("boolean", "只看在生图工作台里收藏过的提示词，默认 false"),
            "limit": property("integer", "返回条数，默认 8，最多 50"),
         ]]],
        ["name": "image_prompt_get",
         "description": "取一条提示词的完整内容：全文、相似提示词，以及这一类画面的写法指南（适用场景、要点、常见的坑）。id 来自 image_prompt_search。",
         "inputSchema": ["type": "object", "properties": [
            "id": property("string", "提示词 id"),
         ], "required": ["id"]]],
        ["name": "image_prompt_refine",
         "description": "文本到文本：把一条生图提示词交给对话模型，按指定的方向产出一条新提示词。最常用的是 embed（套用风格，嵌入指定内容）：把这条提示词当作风格与结构的模板，画面内容换成 note 里写的内容，适合看中了提示词库里某个案例的写法、要换成自己的题材。其余方向用来打磨这条提示词本身：detail 丰富细节、realistic 提升真实感、composition 优化构图、style 强化风格、light 光影氛围、concise 精简、text 文字排版、fix 检查修正、translate 译成英文、custom 自定义（要求写在 note 里）。每次调用会用到一个对话模型并计入用量；可选的模型见不传 prompt 时的返回，不传 model 用排在最前面的那个",
         "inputSchema": ["type": "object", "properties": [
            "prompt": property("string", "参考提示词：要套用它的风格，或要打磨的那条；不传时只返回可选项"),
            "direction": ["type": "string", "description": "优化方向", "enum": PromptRefine.directions.map { $0.id }],
            "note": property("string", "embed 时写指定内容（要画什么），custom 时写优化要求，这两个方向必填；其余方向是可选的补充要求"),
            "model": property("string", "用来改写的对话模型，可写「供应商/模型」；不填用排在最前面的那个"),
         ]]],
        ["name": "image_recent",
         "description": "最近的生成记录（id、时间、模型、提示词摘要、文件路径）",
         "inputSchema": ["type": "object", "properties": [
            "limit": property("integer", "返回条数，默认 10"),
         ]]],
        ["name": "image_delete",
         "description": "删除一条生成记录，连同默认目录里的图片文件",
         "inputSchema": ["type": "object", "properties": [
            "id": property("string", "记录 id（可从 image_recent 获取）"),
         ], "required": ["id"]]],
        ["name": "image_config",
         "description": "网关与生图的运行配置：地址、端口、图片目录、哪些供应商可用（不返回任何 Key）",
         "inputSchema": ["type": "object", "properties": [:]]],
    ]

    private func text(_ string: String) -> [String: Any] { ["type": "text", "text": string] }

    /// 返回 (content, isError)
    private func callTool(name: String, args: [String: Any], key: ClientKey) async -> ([[String: Any]], Bool) {
        switch name {
        case "image_generate":
            var request = ImageRequest(model: args["model"] as? String, prompt: args["prompt"] as? String ?? "")
            request.negativePrompt = args["negative_prompt"] as? String
            request.aspectRatio = args["aspect_ratio"] as? String
            request.resolution = args["resolution"] as? String
            request.width = ImageRequest.positiveInt(args["width"])
            request.height = ImageRequest.positiveInt(args["height"])
            request.quality = args["quality"] as? String
            request.format = args["format"] as? String
            request.seed = ImageRequest.positiveInt(args["seed"])
            request.count = ImageRequest.positiveInt(args["n"]) ?? 1
            request.params = args["params"] as? [String: Any] ?? [:]
            request.saveDirectory = args["save_dir"] as? String
            do {
                request.references = try ImageRequest.references(in: args)
            } catch {
                // 引用图读不出来（路径不对、不是图片、带了太多张）是调用方的问题，直接说清楚
                return ([text("生成失败：\(error.localizedDescription)")], true)
            }
            // 最多等 25 秒（客户端对工具调用有 30 秒上限，留出余量）；没完成就转后台任务
            let waitSeconds = Double(min(max(ImageRequest.positiveInt(args["wait_seconds"]) ?? 20, 5), 25))
            let box = JobBox()
            let task = Task {
                let settled = await self.generate(request, key: key)
                box.finish(settled)
                return settled
            }
            _ = task  // 任务独立运行；等待只看 box，超时后生成继续
            if let settled = await Self.waitFor(box, seconds: waitSeconds) {
                return imageResponse(settled, inline: args["return_inline"] as? Bool == true)
            }
            let jobID = UUID().uuidString.lowercased()
            jobsLock.withLock {
                purgeStaleJobsLocked()
                jobs[jobID] = ActiveJob(result: box)
            }
            return ([text("生图仍在进行（上游一般 30-90 秒），已转为后台任务，图片完成后会照常落盘并记入历史。\ntask_id: \(jobID)\n请调用 get_image_result 继续等待；不要重复提交 image_generate，会重复扣费。")], false)

        case "get_image_result":
            guard let id = args["task_id"] as? String else { return ([text("缺少 task_id")], true) }
            let (delivered, box) = jobsLock.withLock { (jobs[id]?.delivered, jobs[id]?.result) }
            if let delivered { return (delivered.content, delivered.isError) }
            guard let box else { return ([text("任务不存在或已过期：\(id)")], true) }
            guard let settled = await Self.waitFor(box, seconds: 25) else {
                return ([text("仍在生成，请稍后再调 get_image_result（task_id: \(id)）")], false)
            }
            let response = imageResponse(settled, inline: false)
            jobsLock.withLock {
                if var job = jobs[id] {
                    job.delivered = response
                    job.finishedAt = Date()
                    jobs[id] = job
                }
            }
            return response

        case "image_prompt_search":
            var query = ImagePromptSearch.Query()
            query.text = args["query"] as? String ?? ""
            query.category = args["category"] as? String
            query.favoritesOnly = args["favorites"] as? Bool == true
            query.limit = ImageRequest.positiveInt(args["limit"]) ?? 8
            return ([text(prettyJSON(promptSearchObject(service.searchPrompts(query))))], false)

        case "image_prompt_get":
            guard let id = args["id"] as? String else { return ([text("缺少 id")], true) }
            guard let detail = service.promptDetail(id: id) else {
                return ([text("提示词不存在：\(id)。可先用 image_prompt_search 找到 id")], true)
            }
            return ([text(prettyJSON(promptGetObject(detail)))], false)

        case "image_models":
            let provider = (args["provider"] as? String)?.lowercased()
            let specs = await engine.imageCatalog().filter { provider == nil || $0.provider.rawValue == provider }
            let models = specs.map(Self.jsonObject(for:))
            if models.isEmpty { return ([text("没有可用的图片模型。请确认网关已开启，且至少有一家供应商配置了生图端点和可调度的账户")], false) }
            return ([text(prettyJSON(["models": models]))], false)

        case "image_recent":
            let limit = min(max(ImageRequest.positiveInt(args["limit"]) ?? 10, 1), 60)
            let items = service.history().prefix(limit).map { item -> [String: Any] in
                var entry: [String: Any] = ["id": item.id, "time": ISO8601DateFormatter().string(from: item.time),
                                            "model": item.model, "prompt": String(item.prompt.prefix(80)), "files": item.files]
                // 工作台异步提交的记录：完成前是 running，失败时带原因
                if let status = item.status {
                    entry["status"] = status
                    if let error = item.error { entry["error"] = error }
                }
                return entry
            }
            return ([text(items.isEmpty ? "暂无生成记录" : prettyJSON(["items": Array(items)]))], false)

        case "image_delete":
            guard let id = args["id"] as? String else { return ([text("缺少 id")], true) }
            let deleted = service.deleteHistory(id: id)
            return ([text(deleted ? "已删除记录 \(id)" : "记录 \(id) 不存在")], !deleted)

        case "image_config":
            return ([text(prettyJSON(await configObject()))], false)

        case "image_prompt_refine":
            // 不带 prompt：只列出可选的方向与模型
            if args["prompt"] == nil { return ([text(prettyJSON(await refineOptionsObject()))], false) }
            switch await refine(args, key: key) {
            case .failure(let failure):
                return ([text("优化失败：\(failure.message)")], true)
            case .success(let refined):
                return ([text(prettyJSON(refineObject(refined)))], false)
            }

        default:
            return ([text("未知工具：\(name)")], true)
        }
    }

    // MARK: JSON 与 HTTP 应答

    private static func encode<T: Encodable>(_ value: T) -> Any {
        (try? Self.encoder.encode(value)).flatMap { try? JSONSerialization.jsonObject(with: $0) } ?? NSNull()
    }

    private func prettyJSON(_ object: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    private func rpcResult(id: Any, _ result: [String: Any]) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "result": result]
    }

    private func rpcError(code: Int, message: String, id: Any) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]]
    }

    private func sendFailure(_ failure: GenerationFailure, writer: HTTPResponseWriter) async -> Bool {
        let type = failure.status == 401 ? "authentication_error" : failure.status >= 500 ? "server_error" : "invalid_request_error"
        return await sendError(writer, status: failure.status, type: type, message: failure.message, retryAfter: failure.retryAfter)
    }

    private func sendError(_ writer: HTTPResponseWriter, status: Int, type: String, message: String, retryAfter: Date? = nil) async -> Bool {
        var headers: [(String, String)] = [("Content-Type", "application/json; charset=utf-8"), ("Cache-Control", "no-store")]
        if let retryAfter {
            let seconds = retryAfter.timeIntervalSinceNow
            if seconds <= 30 { headers.append(("Retry-After", "\(max(1, Int(seconds.rounded(.up))))")) }
        }
        let object: [String: Any] = ["error": ["type": type, "message": message]]
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return false }
        return await send(data, status: status, headers: headers, writer: writer)
    }

    private func sendJSON(_ object: Any, status: Int, writer: HTTPResponseWriter) async -> Bool {
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return false }
        return await send(data, status: status,
                          headers: [("Content-Type", "application/json; charset=utf-8"), ("Cache-Control", "no-store")], writer: writer)
    }

    private func sendText(_ string: String, status: Int, headers: [(String, String)] = [], writer: HTTPResponseWriter) async -> Bool {
        await send(Data(string.utf8), status: status, headers: headers + [("Content-Type", "text/plain; charset=utf-8")], writer: writer)
    }

    private func sendFile(_ url: URL, contentType: String, cache: String, headOnly: Bool, writer: HTTPResponseWriter) async -> Bool {
        guard let data = try? Data(contentsOf: url) else {
            return await sendText("Not Found", status: 404, writer: writer)
        }
        do {
            try await writer.respond(status: 200, headers: [("Content-Type", contentType), ("Cache-Control", cache),
                                                             ("X-Content-Type-Options", "nosniff"), ("Referrer-Policy", "no-referrer")],
                                     framing: .contentLength(data.count))
            if !headOnly { try await writer.write(data) }
            try await writer.finish()
            return true
        } catch {
            writer.abort()
            return false
        }
    }

    private func send(_ data: Data, status: Int, headers: [(String, String)], headOnly: Bool = false,
                      writer: HTTPResponseWriter) async -> Bool {
        do {
            try await writer.respond(status: status, headers: headers, framing: .contentLength(data.count))
            if !headOnly, !data.isEmpty { try await writer.write(data) }
            try await writer.finish()
            return true
        } catch {
            writer.abort()
            return false
        }
    }
}
