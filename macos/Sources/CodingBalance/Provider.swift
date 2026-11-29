import Foundation

// MARK: - Provider 抽象（当前仅火山方舟，后续可扩展其他平台）

enum ProviderError: LocalizedError {
    case network(String)
    case http(Int, String)
    case invalidResponse
    case api(code: String, message: String)
    case notImplemented

    var errorDescription: String? {
        switch self {
        case .network(let s): return "网络错误：\(s)"
        case .http(let code, let body): return "HTTP \(code)：\(body.prefix(200))"
        case .invalidResponse: return "响应格式异常"
        case .api(let code, let message): return "[\(code)] \(message)"
        case .notImplemented: return "该平台暂未支持"
        }
    }
}

protocol Provider {
    var kind: ProviderKind { get }
    /// 拉取账户余额快照
    func fetchBalance(account: Account) async throws -> BalanceSnapshot
    /// 校验凭据是否可用
    func validate(account: Account) async throws
    /// 拉取可用模型及限流（RPM/TPM，QPS≈RPM/60）与价格
    func fetchModels(account: Account) async throws -> [ModelInfo]
}

func makeProvider(_ kind: ProviderKind) -> Provider {
    switch kind {
    case .ark: return ArkProvider()
    case .venice: return VeniceProvider()
    }
}

// MARK: - 出网代理

/// 把形如 http://127.0.0.1:7897 的代理地址应用到 URLSession 配置。
/// 留空或无法解析时不做改动，跟随系统代理
enum NetworkProxy {
    static func apply(_ proxyURL: String?, to config: URLSessionConfiguration) {
        let trimmed = proxyURL?.trimmingCharacters(in: .whitespaces) ?? ""
        guard !trimmed.isEmpty,
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              let host = url.host,
              ["http", "https"].contains(scheme) else { return }
        let port = url.port ?? (scheme == "https" ? 443 : 80)
        config.connectionProxyDictionary = [
            kCFNetworkProxiesHTTPEnable as String: true,
            kCFNetworkProxiesHTTPProxy as String: host,
            kCFNetworkProxiesHTTPPort as String: port,
            kCFNetworkProxiesHTTPSEnable as String: true,
            kCFNetworkProxiesHTTPSProxy as String: host,
            kCFNetworkProxiesHTTPSPort as String: port,
        ]
    }
}
