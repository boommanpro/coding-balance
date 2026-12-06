import Foundation

// MARK: - 适配器约定
//
// 「某一家供应商的生图接口怎么调」只存在于适配器里：目录怎么翻成统一的能力描述、
// 统一请求怎么翻成原生请求体、原生响应怎么翻成统一结果。这些函数都是纯函数，不碰网络。
// 怎么发（账户、转移、冷却、凭据）由 GatewayEngine 负责，与适配器无关。

enum ImageAdapterError: LocalizedError {
    case providerMismatch
    case invalidResponse(String)
    /// 这家只收得了字节形式的引用图，请求里却有网址形式的
    case urlReferencesUnsupported
    /// 请求带了引用图，但这个模型不支持
    case referencesUnsupported(String)

    var errorDescription: String? {
        switch self {
        case .providerMismatch: return "适配器与模型所属的供应商不一致"
        case .invalidResponse(let detail): return "上游响应无法识别：\(detail)"
        case .urlReferencesUnsupported: return "这家供应商的引用图只支持 base64、data URL 或本地文件，不支持网址"
        case .referencesUnsupported(let model): return "模型 \(model) 不支持引用图"
        }
    }
}

/// 适配器翻出来的原生请求
struct NativeImageRequest {
    /// 相对生图端点的路径
    var path: String
    var body: Data
    var contentType = "application/json"
    /// 上游成功时直接回图片文件，而不是包着 base64 的 JSON（比如多图编辑接口）
    var binaryResponse = false

    init(path: String, body: Data, contentType: String = "application/json", binaryResponse: Bool = false) {
        self.path = path
        self.body = body
        self.contentType = contentType
        self.binaryResponse = binaryResponse
    }
}

protocol ImageProviderAdapter {
    /// 这个适配器服务的供应商
    var provider: ProviderKind { get }

    /// 目录接口的路径（相对生图端点）。nil 表示这家没有目录接口，改用应用自己的模型目录
    var catalogPath: String? { get }
    /// 目录接口之外还要拉的其他清单（相对生图端点），比如 Venice 的编辑模型目录。
    /// 拉不到不影响主目录：只是先不知道哪些模型能带引用图
    var extraCatalogPaths: [String] { get }
    /// 把目录接口的返回翻成统一的能力描述。extraCatalogs 以路径为键，拉不到的那个不出现
    func modelSpecs(fromCatalog data: Data, extraCatalogs: [String: Data]) -> [ImageModelSpec]
    /// 没有目录接口时，从应用已知的模型里挑出图片模型
    func modelSpecs(fromModels models: [ModelInfo]) -> [ImageModelSpec]

    /// 统一请求 → 原生请求。带不带引用图走哪个接口由适配器决定
    func upstreamRequest(_ request: ImageRequest, model: ImageModelSpec) throws -> NativeImageRequest
    /// 原生响应 → 统一结果
    func parseResponse(_ data: Data) throws -> ImageResult
    /// 原生响应直接是图片文件时（NativeImageRequest.binaryResponse）的解析。headers 是上游的响应头
    func parseBinaryResponse(_ data: Data, headers: [(String, String)]) throws -> ImageResult
}

extension ImageProviderAdapter {
    var catalogPath: String? { nil }
    var extraCatalogPaths: [String] { [] }
    func modelSpecs(fromCatalog data: Data) -> [ImageModelSpec] { [] }
    func modelSpecs(fromCatalog data: Data, extraCatalogs: [String: Data]) -> [ImageModelSpec] {
        modelSpecs(fromCatalog: data)
    }
    func modelSpecs(fromModels models: [ModelInfo]) -> [ImageModelSpec] { [] }
    func parseBinaryResponse(_ data: Data, headers: [(String, String)]) throws -> ImageResult {
        guard let format = ImageFormat.detect(data) else {
            throw ImageAdapterError.invalidResponse("响应不是图片")
        }
        return ImageResult(images: [data], format: format)
    }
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
