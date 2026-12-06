import CryptoKit
import Foundation

// MARK: - 线协议与推理端点

/// 线协议：客户端与上游必须一致（V1 只透传，不做格式转换）
enum WireProtocol: String {
    case anthropic
    case openai

    var displayName: String {
        switch self {
        case .anthropic: return "Anthropic"
        case .openai: return "OpenAI"
        }
    }
}

/// 推理端点：方舟 Coding Plan 的两个兼容入口，以及 Venice 的 OpenAI 兼容入口
enum InferenceEndpoints {
    static func upstream(provider: ProviderKind, proto: WireProtocol) -> URL? {
        switch (provider, proto) {
        case (.ark, .anthropic):
            return URL(string: "https://ark.cn-beijing.volces.com/api/coding")
        case (.ark, .openai):
            return URL(string: "https://ark.cn-beijing.volces.com/api/coding/v3")
        case (.venice, .openai):
            return URL(string: "https://api.venice.ai/api/v1")
        case (.venice, .anthropic):
            return nil   // Venice 不提供 Anthropic 协议
        }
    }

    /// 生图端点：适配器生成的原生请求以它为基础地址。
    /// 目前只有 Venice。方舟的图片接口是否在 Coding Plan 的地址下尚未确认，确认后在这里加一行，
    /// 并在 ImageAdapters 里登记方舟
    static func image(provider: ProviderKind) -> URL? {
        switch provider {
        case .venice: return URL(string: "https://api.venice.ai/api/v1")
        case .ark: return nil
        }
    }

    static var imageTable: [ProviderKind: URL] {
        var table: [ProviderKind: URL] = [:]
        for provider in ProviderKind.allCases {
            if let url = image(provider: provider) { table[provider] = url }
        }
        return table
    }
}

// MARK: - 路由解析

/// 解析后的路由
struct ResolvedRoute: Equatable {
    let proto: WireProtocol
    /// nil 表示由模型名决定供应商
    let provider: ProviderKind?
    /// 上游路径：已去掉入口前缀与 /v1
    let upstreamPath: String
}

enum RouteResolver {
    /// 把入口路径翻译成「线协议 + 供应商 + 上游路径」，不认识的路径返回 nil
    static func resolve(path: String) -> ResolvedRoute? {
        func stripV1(_ rest: String) -> String {
            rest.hasPrefix("/v1/") ? String(rest.dropFirst(3)) : rest
        }
        if path == "/v1/messages" {
            return ResolvedRoute(proto: .anthropic, provider: nil, upstreamPath: "/v1/messages")
        }
        if path.hasPrefix("/v1/") {
            return ResolvedRoute(proto: .openai, provider: nil, upstreamPath: stripV1(path))
        }
        // 显式指定供应商：/ark/anthropic/*、/ark/openai/*、/venice/*
        let prefixed: [(String, ProviderKind, WireProtocol)] = [
            ("/ark/anthropic", .ark, .anthropic),
            ("/ark/openai", .ark, .openai),
            ("/venice", .venice, .openai),
        ]
        for (prefix, provider, proto) in prefixed where path.hasPrefix(prefix + "/") {
            let rest = String(path.dropFirst(prefix.count))
            return ResolvedRoute(proto: proto, provider: provider,
                                 upstreamPath: proto == .openai ? stripV1(rest) : rest)
        }
        return nil
    }

    /// 上游 URL：基础地址 + 路径 + 查询串（路径与查询串原样透传）
    static func upstreamURL(base: URL, path: String, query: String?) -> URL? {
        URL(string: base.absoluteString + path + (query.map { "?" + $0 } ?? ""))
    }

    /// 上游路径是不是「按模型寻址的推理端点」。只有这类端点上的 404 才说明这个账户没有这个模型；
    /// 其他路径（比如地址多带了一段）的 404 只是路径打错了，与模型无关。
    /// 必须整段匹配：/chat/completions/chat/completions 这种多了一截的也算路径错误
    static func isModelAddressed(_ upstreamPath: String) -> Bool {
        var rest = upstreamPath.lowercased()
        if rest.hasPrefix("/v1/") { rest.removeFirst(3) }
        return ["/chat/completions", "/completions", "/messages", "/responses", "/embeddings",
                "/image/generate", "/image/multi-edit", "/images/generations", "/images/edits"].contains(rest)
    }
}

enum ModelRouting {
    /// 客户端可以用「ark/模型」「venice/模型」显式指定供应商
    static func providerPrefix(of model: String) -> (provider: ProviderKind, model: String)? {
        let lower = model.lowercased()
        for provider in ProviderKind.allCases where lower.hasPrefix(provider.rawValue + "/") {
            let name = String(model.dropFirst(provider.rawValue.count + 1))
            return name.isEmpty ? nil : (provider, name)
        }
        return nil
    }
}

// MARK: - Host 校验

enum HostRules {
    /// 只接受发往本机回环地址的请求。配合只绑定 127.0.0.1，可以挡住 DNS 重绑定
    static func isLocal(_ host: String?) -> Bool {
        guard let host, !host.isEmpty else { return false }   // HTTP/1.1 必须带 Host
        let lowered = host.lowercased()
        let name: String
        if lowered.hasPrefix("[") {
            // IPv6 字面量：方括号后面只能是空或 :端口
            guard let close = lowered.firstIndex(of: "]") else { return false }
            let rest = lowered[lowered.index(after: close)...]
            guard rest.isEmpty || (rest.first == ":" && rest.dropFirst().allSatisfy(\.isNumber)) else { return false }
            name = String(lowered[lowered.startIndex...close])
        } else if let colon = lowered.lastIndex(of: ":") {
            // 主机名:端口，端口必须是数字
            guard lowered[lowered.index(after: colon)...].allSatisfy(\.isNumber) else { return false }
            name = String(lowered[..<colon])
        } else {
            name = lowered
        }
        return ["127.0.0.1", "localhost", "[::1]"].contains(name) || name.hasSuffix(".localhost")
    }

    /// 网关自己托管的页面（生图工作台）发出的请求带 Origin。只放行「http + 回环主机 + 与监听端口相同」的源，
    /// 其他网页仍然拒绝。Origin 形如 http://127.0.0.1:18790，不带端口时按 80 计
    static func isSelfOrigin(_ origin: String, port: Int?) -> Bool {
        guard let port, let url = URL(string: origin), url.scheme?.lowercased() == "http", let host = url.host,
              url.port == port else { return false }
        return isLocal(host.contains(":") ? "[\(host)]" : host)
    }
}

// MARK: - 请求体里与路由相关的信息

struct RequestBodyInfo {
    /// 请求里的模型名
    var model: String?
    /// 是否流式请求
    var stream = false
    /// 客户端自带的会话标识（Anthropic 的 metadata.user_id、OpenAI 的 prompt_cache_key 等）
    var sessionHint: String?
    /// system 提示词 + 首条用户消息的摘要，客户端没带会话标识时用它识别会话
    var conversationFingerprint: String?

    /// 会话粘性用的键：优先用客户端自带的标识
    func sessionKey(route: ResolvedRoute) -> String? {
        guard let identity = sessionHint ?? conversationFingerprint else { return nil }
        return "\(route.proto.rawValue)/\(route.provider?.rawValue ?? "-")/\(identity)"
    }
}

enum RequestBodyParser {
    static func parse(_ body: Data, headers: [(name: String, value: String)]) -> RequestBodyInfo {
        var info = RequestBodyInfo()
        for name in ["x-session-id", "session_id", "x-conversation-id", "conversation_id"] {
            if let value = headers.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame })?.value,
               !value.isEmpty {
                info.sessionHint = "h:" + value
                break
            }
        }
        // 只解析常规大小的请求体；超大请求（如带大量图片）不参与会话识别，模型名交由上游判断
        guard !body.isEmpty, body.count <= 16 * 1024 * 1024,
              let root = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            return info
        }
        info.model = (root["model"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        info.stream = (root["stream"] as? Bool) == true
        if info.sessionHint == nil { info.sessionHint = sessionHint(root) }
        info.conversationFingerprint = fingerprint(root)
        return info
    }

    private static func sessionHint(_ root: [String: Any]) -> String? {
        if let cacheKey = root["prompt_cache_key"] as? String, !cacheKey.isEmpty {
            return "c:" + cacheKey
        }
        if let metadata = root["metadata"] as? [String: Any], let user = metadata["user_id"] as? String, !user.isEmpty {
            // Claude Code 的格式是 user_…_account_…_session_<uuid>，只取 session 段
            if let range = user.range(of: "_session_") {
                return "s:" + user[range.upperBound...]
            }
            return "u:" + user
        }
        if let user = root["user"] as? String, !user.isEmpty {
            return "u:" + user
        }
        return nil
    }

    /// 文本内容：字符串，或 {text: …} / {content: …} 块数组
    private static func text(_ value: Any?) -> String {
        if let string = value as? String { return string }
        if let blocks = value as? [Any] {
            return blocks.compactMap { block -> String? in
                guard let dict = block as? [String: Any] else { return nil }
                return (dict["text"] as? String) ?? (dict["content"] as? String)
            }.joined(separator: "\n")
        }
        return ""
    }

    private static func fingerprint(_ root: [String: Any]) -> String? {
        var systemParts: [String] = []
        var firstUser: String?
        if let instructions = root["instructions"] as? String, !instructions.isEmpty {
            systemParts.append(instructions)
        }
        let system = text(root["system"])
        if !system.isEmpty { systemParts.append(system) }

        // Chat Completions 用 messages；Responses 用 input
        let messages = (root["messages"] as? [Any]) ?? (root["input"] as? [Any]) ?? []
        for case let item as [String: Any] in messages {
            guard let role = (item["role"] as? String)?.lowercased() else { continue }
            if role == "system" || role == "developer" {
                let part = text(item["content"])
                if !part.isEmpty { systemParts.append(part) }
            } else if role == "user", firstUser == nil {
                firstUser = text(item["content"])
            }
        }
        let joined = systemParts.joined(separator: "\n") + "\u{1E}" + (firstUser ?? "")
        guard !joined.isEmpty else { return nil }
        return "f:" + SHA256Hex.prefix(joined)
    }
}

enum SHA256Hex {
    /// 字符串的 SHA-256，取前 32 位十六进制
    static func prefix(_ text: String, length: Int = 32) -> String {
        SHA256.hash(data: Data(text.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
            .prefix(length)
            .description
    }
}
