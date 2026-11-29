import Foundation

// MARK: - 适配器约定
//
// 「某一家供应商的生图接口怎么调」只存在于适配器里：目录怎么翻成统一的能力描述、
// 统一请求怎么翻成原生请求体、原生响应怎么翻成统一结果。三个函数都是纯函数，不碰网络。
// 怎么发（账户、转移、冷却、凭据）由 GatewayEngine 负责，与适配器无关。

enum ImageAdapterError: LocalizedError {
    case providerMismatch
    case invalidResponse(String)

    var errorDescription: String? {
        switch self {
        case .providerMismatch: return "适配器与模型所属的供应商不一致"
        case .invalidResponse(let detail): return "上游响应无法识别：\(detail)"
        }
    }
}

protocol ImageProviderAdapter {
    /// 这个适配器服务的供应商
    var provider: ProviderKind { get }

    /// 目录接口的路径（相对生图端点）。nil 表示这家没有目录接口，改用应用自己的模型目录
    var catalogPath: String? { get }
    /// 把目录接口的返回翻成统一的能力描述
    func modelSpecs(fromCatalog data: Data) -> [ImageModelSpec]
    /// 没有目录接口时，从应用已知的模型里挑出图片模型
    func modelSpecs(fromModels models: [ModelInfo]) -> [ImageModelSpec]

    /// 统一请求 → 原生请求。返回路径（相对生图端点）与 JSON 请求体
    func upstreamRequest(_ request: ImageRequest, model: ImageModelSpec) throws -> (path: String, body: Data)
    /// 原生响应 → 统一结果
    func parseResponse(_ data: Data) throws -> ImageResult
}

extension ImageProviderAdapter {
    var catalogPath: String? { nil }
    func modelSpecs(fromCatalog data: Data) -> [ImageModelSpec] { [] }
    func modelSpecs(fromModels models: [ModelInfo]) -> [ImageModelSpec] { [] }
}

// MARK: - 登记表

enum ImageAdapters {
    static let venice = VeniceImageAdapter()

    /// 所有已知供应商的适配器。接新供应商：实现一个适配器，在这里加一行，
    /// 再在 InferenceEndpoints.image 里配上生图端点
    static func table() -> [ProviderKind: ImageProviderAdapter] {
        [.venice: venice, .ark: OpenAIImagesAdapter(provider: .ark)]
    }

    /// 实际可用的：只返回配置了生图端点的供应商
    static func active(endpoints: [ProviderKind: URL]) -> [ProviderKind: ImageProviderAdapter] {
        table().filter { endpoints[$0.key] != nil }
    }
}
