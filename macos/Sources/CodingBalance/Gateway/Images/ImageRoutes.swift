import Foundation

/// 网关上的生图入口。这一层只做协议转换和文件读写，不出现任何一家供应商的字段：
///
///   GET  /、/app.js、/style.css、/docs/…     工作台静态页（公开）
///   GET  /images/<文件名>                    已生成的图片（公开，文件名是随机 UUID）
///   GET  /api/config                        端口、图片目录等非敏感信息（公开）
///   POST /v1/images/generations             OpenAI Images 形状的统一接口
///   GET  /v1/images/models                  合并后的图片模型目录
///   /api/images/models|generate|history|prompts   工作台后端，也是 curl 兜底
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
    private static let staticAssets: Set<String> = ["/index.html", "/app.js", "/style.css", "/favicon.ico"]
    private static let imageExtensions: [String: String] = ["png": "image/png", "jpg": "image/jpeg",
                                                            "jpeg": "image/jpeg", "webp": "image/webp"]

    private var gatewayBase: String { "http://127.0.0.1:\(engine.listenPort ?? 0)" }

    // MARK: 路径归属

    /// 这个路径是否归生图入口管
    func owns(_ path: String) -> Bool {
        path == "/" || Self.staticAssets.contains(path) || path.hasPrefix("/docs") || path.hasPrefix("/images/")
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
        guard let file = staticFile(for: path) else {
            return await sendText("Not Found", status: 404, writer: writer)
        }
        // 工作台文档里带上工作台专用 Key，页面不用让用户填写。只注入这一份文档：
        // 别的网页读不到 HTML，却可以用 <script src> 读走任何能当脚本解析的文件
        if file.url.deletingLastPathComponent() == webRoot, file.url.lastPathComponent == "index.html" {
            return await sendWorkbenchDocument(file.url, headOnly: headOnly, writer: writer)
        }
        return await sendFile(file.url, contentType: file.type, cache: "no-cache", headOnly: headOnly, writer: writer)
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

    private func parseGenerateBody(_ request: HTTPRequest) -> Result<ImageRequest, GenerationFailure> {
        guard let json = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any] else {
            return .failure(GenerationFailure(status: 400, message: "请求体不是 JSON 对象", retryAfter: nil))
        }
        do {
            return .success(try ImageRequest(json: json))
        } catch {
            return .failure(GenerationFailure(status: 400, message: error.localizedDescription, retryAfter: nil))
        }
    }

    /// POST /v1/images/generations：OpenAI Images 形状。默认回 url（与 OpenAI 一致），response_format=b64_json 回内容
    private func handleGenerate(_ request: HTTPRequest, writer: HTTPResponseWriter, key: ClientKey?, openAI: Bool) async -> Bool {
        let raw: ImageRequest
        switch parseGenerateBody(request) {
        case .failure(let failure): return await sendFailure(failure, writer: writer)
        case .success(let parsed): raw = parsed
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
            let library = service.promptLibrary()
            return await sendJSON(["categories": Self.encode(library.categories), "negativeCommon": library.negativeCommon,
                                   "items": Self.encode(library.items)], status: 200, writer: writer)
        case ("/prompts", "POST"):
            guard let json = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any] else {
                return await sendError(writer, status: 400, type: "invalid_request_error", message: "请求体不是 JSON 对象")
            }
            let item = service.addPrompt(title: json["title"] as? String ?? "", prompt: json["prompt"] as? String ?? "",
                                         negative: json["negative"] as? String)
            guard !item.title.isEmpty, !item.prompt.isEmpty else {
                return await sendError(writer, status: 400, type: "invalid_request_error", message: "title 与 prompt 必填")
            }
            return await sendJSON(Self.encode(item), status: 200, writer: writer)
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
                return await sendJSON(["ok": true], status: 200, writer: writer)
            }
            return await notFound()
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
                    "instructions": "image_generate 生成图片并保存到本地；image_models 查看可用模型；不传 model 用推荐的默认模型",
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

    private static func property(_ type: String, _ description: String) -> [String: Any] {
        ["type": type, "description": description]
    }

    /// 工具清单。名字和参数都不带供应商字样；供应商特有的东西走 params
    static let toolDefinitions: [[String: Any]] = [
        ["name": "image_generate",
         "description": "生成图片并保存到本地，返回文件绝对路径。模型与各自支持的参数见 image_models；不传 model 用推荐的默认模型。",
         "inputSchema": ["type": "object", "properties": [
            "prompt": property("string", "画面描述（必填）"),
            "model": property("string", "模型，可写「供应商/模型」；不填用推荐默认模型。可用模型见 image_models"),
            "negative_prompt": property("string", "负面提示词（模型支持时生效）"),
            "aspect_ratio": property("string", "宽高比，如 16:9、1:1"),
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
         ], "required": ["prompt"]]],
        ["name": "image_models",
         "description": "列出可用的图片模型：所属供应商、尺寸能力、质量档位、是否支持负面提示词与种子、价格",
         "inputSchema": ["type": "object", "properties": [
            "provider": property("string", "只看某一家。取值见 image_config 返回的 providers"),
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
            switch await generate(request, key: key) {
            case .failure(let failure):
                return ([text("生成失败：\(failure.message)")], true)
            case .success(let (item, images)):
                var lines = ["已生成 \(images.count) 张图片："]
                for file in item.files { lines.append("  本地文件: \(file)") }
                let detail = [item.aspectRatio, item.resolution, item.quality, item.format].compactMap { $0 }.joined(separator: " ")
                lines.append("模型: \(item.model)" + (detail.isEmpty ? "" : " | 参数: \(detail)"))
                var content: [[String: Any]] = [text(lines.joined(separator: "\n"))]
                if args["return_inline"] as? Bool == true {
                    for image in images {
                        content.append(["type": "image", "data": image.base64EncodedString(),
                                        "mimeType": Self.imageExtensions[item.format] ?? "image/png"])
                    }
                }
                return (content, false)
            }

        case "image_models":
            let provider = (args["provider"] as? String)?.lowercased()
            let specs = await engine.imageCatalog().filter { provider == nil || $0.provider.rawValue == provider }
            let models = specs.map(Self.jsonObject(for:))
            if models.isEmpty { return ([text("没有可用的图片模型。请确认网关已开启，且至少有一家供应商配置了生图端点和可调度的账户")], false) }
            return ([text(prettyJSON(["models": models]))], false)

        case "image_recent":
            let limit = min(max(ImageRequest.positiveInt(args["limit"]) ?? 10, 1), 60)
            let items = service.history().prefix(limit).map { item -> [String: Any] in
                ["id": item.id, "time": ISO8601DateFormatter().string(from: item.time), "model": item.model,
                 "prompt": String(item.prompt.prefix(80)), "files": item.files]
            }
            return ([text(items.isEmpty ? "暂无生成记录" : prettyJSON(["items": Array(items)]))], false)

        case "image_delete":
            guard let id = args["id"] as? String else { return ([text("缺少 id")], true) }
            let deleted = service.deleteHistory(id: id)
            return ([text(deleted ? "已删除记录 \(id)" : "记录 \(id) 不存在")], !deleted)

        case "image_config":
            return ([text(prettyJSON(await configObject()))], false)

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
            try await writer.respond(status: 200, headers: [("Content-Type", contentType), ("Cache-Control", cache)],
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
