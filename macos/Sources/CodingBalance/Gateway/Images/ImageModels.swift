import Foundation

// MARK: - 生图的统一模型
//
// 入口（HTTP 接口、MCP、工作台）、生图服务、历史记录都只认这三个类型。
// 某一家供应商的字段（比如 Venice 的 variants、steps）只出现在对应的适配器里。

/// 模型的尺寸能力
enum ImageSizing: Equatable, Codable {
    /// 比例加分辨率档位，比如 16:9 + 2K
    case tiered(aspects: [String], tiers: [String], defaultAspect: String?, defaultTier: String?)
    /// 只选比例
    case aspect(ratios: [String], defaultRatio: String?)
    /// 直接给像素尺寸，边长要落在允许范围内并按 divisor 对齐
    case pixel(minSide: Int, maxSide: Int, divisor: Int, defaultWidth: Int, defaultHeight: Int)
    /// 这家不约束尺寸：给什么传什么
    case freeform

    /// 给界面和 JSON 用的模式名
    var mode: String {
        switch self {
        case .tiered: return "tiered"
        case .aspect: return "aspect"
        case .pixel: return "pixel"
        case .freeform: return "freeform"
        }
    }
}

/// 采样步数的范围
struct ImageStepRange: Equatable, Codable {
    var defaultSteps: Int
    var max: Int
}

/// 模型的引用图能力：能不能带参考图，最多几张
struct ImageReferenceCapability: Equatable, Codable {
    /// 最多可带几张；0 表示这家明确不支持
    var limit: Int
    /// 能否逐张指定强度（风格参考）
    var strength = false
    /// 实际承接引用图的模型。带引用图时请求会切到它（比如同族的编辑模型），只用来展示
    var via: String? = nil
    /// 带引用图时能不能不指定比例、沿用首图的
    var autoAspect = false
    /// 带引用图时不生效的参数
    var omits: [String] = []

    var isSupported: Bool { limit > 0 }

    init(limit: Int, strength: Bool = false, via: String? = nil, autoAspect: Bool = false, omits: [String] = []) {
        self.limit = limit
        self.strength = strength
        self.via = via
        self.autoAspect = autoAspect
        self.omits = omits
    }
}

/// 一个图片模型的统一能力描述
struct ImageModelSpec: Identifiable, Equatable, Codable {
    var provider: ProviderKind
    /// 不带供应商前缀的模型 ID
    var model: String
    var name: String
    var sizing: ImageSizing
    /// 支持的质量档位。nil 表示这家不约束、由上游校验；空数组表示明确不支持；非空是允许的档位
    var qualities: [String]? = nil
    /// 有采样步数的模型才有
    var steps: ImageStepRange? = nil
    /// params 里会被原样交给上游的键。nil 表示这家不限制
    var passthroughParams: [String]? = nil
    /// 适配器建议的默认参数：请求的 params 里没给时补上。比如某家默认隐藏水印
    var defaultParams: [String: JSONScalar]? = nil
    var supportsNegativePrompt = false
    var supportsSeed = false
    var maxVariants = 1
    var promptLimit = 2000
    var offline = false
    /// 价格说明，只用来展示
    var pricing: String? = nil
    var traits: [String] = []
    /// 引用图能力。nil 表示这家没有声明，带不带都交给上游判断
    var references: ImageReferenceCapability? = nil
    /// 供应商适配器推荐的默认模型
    var recommended = false

    var id: String { ref }
    /// 客户端引用用的全名：供应商/模型
    var ref: String { "\(provider.rawValue)/\(model)" }
}

/// 一张引用图：图生图、编辑或风格参考的输入
struct ImageReference: Equatable {
    /// 图片内容的来源：网关手里的字节，或交给上游自己去取的公网地址
    enum Source: Equatable {
        case data(Data)
        case url(URL)
    }

    var source: Source
    /// png / jpeg / webp；网址形式还不知道内容时为 nil
    var format: String? = nil
    /// 强度 0~1。只有声明支持强度的模型才会带上
    var strength: Double? = nil

    /// 单张引用图的上限
    static let byteLimit = 10 * 1024 * 1024
    /// 所有引用图加起来的上限：base64 之后还要连同提示词塞进上游 32MiB 的请求体上限
    static let totalByteLimit = 20 * 1024 * 1024

    var data: Data? {
        if case .data(let data) = source { return data }
        return nil
    }
    var byteCount: Int { data?.count ?? 0 }

    /// 字节形式的引用图，格式按文件头判断
    init(data: Data, strength: Double? = nil) {
        self.source = .data(data)
        self.format = ImageFormat.detect(data)
        self.strength = strength
    }

    /// 网址形式的引用图
    init(url: URL, strength: Double? = nil) {
        self.source = .url(url)
        self.strength = strength
    }
}

/// 把请求里的引用图读成统一模型
enum ImageReferenceParser {
    /// 为什么读不出来。拼进「第 N 张引用图……」里
    struct Failure: Error {
        var reason: String
    }

    /// 请求里的一项可以是：
    ///   - base64 字符串或 data URL（data:image/png;base64,…）
    ///   - 本地图片的绝对路径，给能直接读到文件的本地工具用
    ///   - http(s) 地址，由上游自己去取；这家供应商不收网址时在适配器那一步报错
    ///   - { "image": 上面任意一种, "strength": 0~1 }
    static func parse(_ value: Any) -> Result<ImageReference, Failure> {
        if let object = value as? [String: Any] {
            guard let image = object["image"] as? String else { return .failure(Failure(reason: "要写成 { \"image\": …, \"strength\": … }")) }
            var strength: Double?
            if let number = object["strength"] as? NSNumber { strength = min(max(number.doubleValue, 0), 1) }
            return parse(image).map { reference in
                var reference = reference
                reference.strength = strength
                return reference
            }
        }
        guard let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
            return .failure(Failure(reason: "要写成字符串"))
        }
        if text.lowercased().hasPrefix("data:") {
            // data:image/png;base64,……
            guard let comma = text.firstIndex(of: ","), let data = Data(base64Encoded: String(text[text.index(after: comma)...]),
                                                                      options: .ignoreUnknownCharacters),
                  let format = ImageFormat.detect(data) else {
                return .failure(Failure(reason: "不是能识别的图片 data URL"))
            }
            return checked(ImageReference(data: data), format: format)
        }
        let lower = text.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            guard let url = URL(string: text), url.host != nil else { return .failure(Failure(reason: "网址格式不对")) }
            return .success(ImageReference(url: url))
        }
        // 先按裸 base64 试：能解出图片就是它。JPEG 的 base64 以「/9j/」开头、看着像路径，
        // 所以不能先看开头的斜杠；而真正的路径解不出图片头
        if let data = Data(base64Encoded: text, options: .ignoreUnknownCharacters), let format = ImageFormat.detect(data) {
            return checked(ImageReference(data: data), format: format)
        }
        if text.hasPrefix("/") {
            return parseFile(text)
        }
        return .failure(Failure(reason: "不是 PNG / JPEG / WebP 图片"))
    }

    /// 读本地文件。只读普通文件，并且先看大小再读内容，免得路径填错时把一个大文件整个读进来
    private static func parseFile(_ path: String) -> Result<ImageReference, Failure> {
        let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, let size = values.fileSize else {
            return .failure(Failure(reason: "不是文件，或文件不存在：\(path)"))
        }
        guard size <= ImageReference.byteLimit else {
            return .failure(Failure(reason: "文件超过单张 \(ImageReference.byteLimit / 1024 / 1024)MB 的上限"))
        }
        guard let data = try? Data(contentsOf: url), let format = ImageFormat.detect(data) else {
            return .failure(Failure(reason: "不是 PNG / JPEG / WebP 图片：\(path)"))
        }
        return checked(ImageReference(data: data), format: format)
    }

    private static func checked(_ reference: ImageReference, format: String) -> Result<ImageReference, Failure> {
        guard reference.byteCount <= ImageReference.byteLimit else {
            return .failure(Failure(reason: "超过单张 \(ImageReference.byteLimit / 1024 / 1024)MB 的上限"))
        }
        var reference = reference
        reference.format = format
        return .success(reference)
    }

    /// 发给上游时用的地址：字节形式的写成 data URL，网址形式的原样
    static func locator(_ reference: ImageReference) -> String {
        switch reference.source {
        case .url(let url): return url.absoluteString
        case .data(let data):
            return "data:image/\(reference.format == "jpeg" ? "jpeg" : reference.format ?? "png");base64," + data.base64EncodedString()
        }
    }
}

/// 一次生图请求（与供应商无关）
struct ImageRequest {
    enum ParseError: LocalizedError {
        case missingPrompt
        /// 第几张、什么问题
        case reference(index: Int, reason: String)
        case referencesTooLarge(limit: Int)

        var errorDescription: String? {
            switch self {
            case .missingPrompt: return "prompt 不能为空"
            case .reference(let index, let reason): return "第 \(index) 张引用图\(reason)"
            case .referencesTooLarge(let limit): return "引用图合计不能超过 \(limit / 1024 / 1024)MB"
            }
        }
    }

    /// 可带「供应商/」前缀；不填用推荐的默认模型
    var model: String?
    var prompt: String
    var negativePrompt: String? = nil
    /// 张数
    var count = 1
    var aspectRatio: String? = nil
    var resolution: String? = nil
    var width: Int? = nil
    var height: Int? = nil
    var quality: String? = nil
    /// 输出格式：png / jpeg / webp；不填由适配器决定
    var format: String? = nil
    var seed: Int? = nil
    /// 供应商特有的参数，由适配器决定哪些可以透传
    var params: [String: Any] = [:]
    /// 引用图：图生图、编辑或风格参考的输入。模型支持时生效
    var references: [ImageReference] = []
    /// 另存到哪个目录（绝对路径）。只对本地入口有意义，不进上游请求
    var saveDirectory: String? = nil
    /// 上游返回内容的形式：url / b64_json。只对 HTTP 接口有意义
    var responseFormat: String? = nil

    init(model: String? = nil, prompt: String) {
        self.model = model
        self.prompt = prompt
    }

    /// 从 JSON 请求体读取：OpenAI Images 的字段，加上几个扩展键
    /// （aspect_ratio、resolution、negative_prompt、seed、format、params、images）
    init(json: [String: Any]) throws {
        guard let prompt = json["prompt"] as? String, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ParseError.missingPrompt
        }
        self.init(model: json["model"] as? String, prompt: prompt)
        if let model, model.isEmpty { self.model = nil }
        count = Self.positiveInt(json["n"]) ?? 1
        // OpenAI 的 size 是「宽x高」；写成比例（16:9）也接受
        if let size = json["size"] as? String {
            let lowered = size.lowercased()
            if lowered.contains("x"), let mark = lowered.firstIndex(of: "x") {
                width = Int(lowered[..<mark].trimmingCharacters(in: .whitespaces))
                height = Int(lowered[lowered.index(after: mark)...].trimmingCharacters(in: .whitespaces))
            } else if lowered.contains(":"), lowered != "auto" {
                aspectRatio = size
            }
        }
        aspectRatio = aspectRatio ?? (json["aspect_ratio"] as? String)
        resolution = json["resolution"] as? String
        negativePrompt = json["negative_prompt"] as? String
        quality = json["quality"] as? String
        format = json["format"] as? String
        seed = Self.positiveInt(json["seed"])
        params = json["params"] as? [String: Any] ?? [:]
        responseFormat = json["response_format"] as? String
        references = try Self.references(in: json)
    }

    /// 从「images」（数组）与「image」（单个或数组）两个键里读引用图，先 images 后 image。
    /// HTTP 接口与 MCP 的参数名一致，两边共用
    static func references(in json: [String: Any]) throws -> [ImageReference] {
        var values: [Any] = json["images"] as? [Any] ?? []
        if let single = json["image"], !(single is NSNull) { values += (single as? [Any]) ?? [single] }
        var result: [ImageReference] = []
        for (index, value) in values.enumerated() {
            // 客户端常把没填的可选参数写成 null
            if value is NSNull { continue }
            switch ImageReferenceParser.parse(value) {
            case .failure(let failure): throw ParseError.reference(index: index + 1, reason: failure.reason)
            case .success(let reference): result.append(reference)
            }
        }
        guard result.reduce(0, { $0 + $1.byteCount }) <= ImageReference.totalByteLimit else {
            throw ParseError.referencesTooLarge(limit: ImageReference.totalByteLimit)
        }
        return result
    }

    /// 数字可能是整数、浮点或数字字符串；不是正整数返回 nil
    static func positiveInt(_ value: Any?) -> Int? {
        if let number = value as? NSNumber {
            let double = number.doubleValue
            guard double >= 0, double.rounded() == double, double <= Double(Int32.max) else { return nil }
            return Int(double)
        }
        if let text = value as? String { return Int(text.trimmingCharacters(in: .whitespaces)) }
        return nil
    }
}

/// 上游返回的一次生图结果
struct ImageResult {
    /// 图片二进制
    var images: [Data] = []
    /// png / jpeg / webp
    var format = "png"
    var seed: Int? = nil
    var inferenceMs: Int? = nil
    /// 上游只给了下载地址、没给内容时，由服务层下载后补进 images
    var remoteURLs: [URL] = []

    var isEmpty: Bool { images.isEmpty && remoteURLs.isEmpty }
}

/// 能写进 JSON 的标量：默认参数用
enum JSONScalar: Codable, Equatable {
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)

    var value: Any {
        switch self {
        case .bool(let value): return value
        case .int(let value): return value
        case .double(let value): return value
        case .string(let value): return value
        }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int.self) {
            self = .int(value)
        } else if let value = try? container.decode(Double.self) {
            self = .double(value)
        } else {
            self = .string(try container.decode(String.self))
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .bool(let value): try container.encode(value)
        case .int(let value): try container.encode(value)
        case .double(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        }
    }
}

/// 根据文件头判断图片格式
enum ImageFormat {
    static func detect(_ data: Data) -> String? {
        guard data.count >= 12 else { return nil }
        let bytes = [UInt8](data.prefix(12))
        if bytes[0] == 0x89, bytes[1] == 0x50, bytes[2] == 0x4E, bytes[3] == 0x47 { return "png" }
        if bytes[0] == 0xFF, bytes[1] == 0xD8, bytes[2] == 0xFF { return "jpeg" }
        if bytes[0] == 0x52, bytes[1] == 0x49, bytes[2] == 0x46, bytes[3] == 0x46,
           bytes[8] == 0x57, bytes[9] == 0x45, bytes[10] == 0x42, bytes[11] == 0x50 { return "webp" }
        return nil
    }

    static func fileExtension(_ format: String) -> String {
        format.lowercased() == "jpeg" ? "jpg" : format.lowercased()
    }
}

// MARK: - 历史记录

/// 一条历史里带的引用图
struct ImageReferenceRecord: Codable, Equatable {
    /// 预览地址：存在默认目录里的引用图是站内路径（/images/文件名），网址形式的就是那个网址
    var image: String
    var strength: Double? = nil
}

/// 一条生图历史
struct ImageHistoryItem: Codable, Identifiable, Equatable {
    var id: String
    var time: Date
    /// 供应商 rawValue
    var provider: String
    var account: String
    /// 供应商/模型
    var model: String
    var prompt: String
    var negativePrompt: String? = nil
    var aspectRatio: String? = nil
    var resolution: String? = nil
    var width: Int? = nil
    var height: Int? = nil
    var quality: String? = nil
    var format: String
    var count: Int
    var seed: Int? = nil
    /// 供应商特有参数的 JSON 原文
    var paramsJSON: String? = nil
    /// 文件的绝对路径
    var files: [String]
    /// 存在默认目录里的文件对应的站内路径（/images/文件名），工作台用来显示缩略图
    var images: [String]
    /// 保存到其他目录时在默认目录里留下的同名副本，随记录删除/裁剪一并清理
    var copies: [String]? = nil
    /// 这次带了的引用图。字节形式的会存一份到默认目录，回填与再次使用都靠它
    var references: [ImageReferenceRecord]? = nil
    var inferenceMs: Int? = nil
    /// 发起请求的客户端 Key 名称
    var client: String
    /// 生成状态：nil（旧记录与已完成的）表示完成；"running" 后台还在生成；"failed" 生成失败
    var status: String? = nil
    /// status == "failed" 时的原因
    var error: String? = nil

    /// 还在后台生成中的记录：界面据此显示进度，完成后才看得到图
    var isRunning: Bool { status == "running" }
}
