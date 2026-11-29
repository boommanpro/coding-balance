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
    /// 供应商适配器推荐的默认模型
    var recommended = false

    var id: String { ref }
    /// 客户端引用用的全名：供应商/模型
    var ref: String { "\(provider.rawValue)/\(model)" }
}

/// 一次生图请求（与供应商无关）
struct ImageRequest {
    enum ParseError: LocalizedError {
        case missingPrompt

        var errorDescription: String? {
            switch self {
            case .missingPrompt: return "prompt 不能为空"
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
    /// 另存到哪个目录（绝对路径）。只对本地入口有意义，不进上游请求
    var saveDirectory: String? = nil
    /// 上游返回内容的形式：url / b64_json。只对 HTTP 接口有意义
    var responseFormat: String? = nil

    init(model: String? = nil, prompt: String) {
        self.model = model
        self.prompt = prompt
    }

    /// 从 JSON 请求体读取：OpenAI Images 的字段，加上几个扩展键
    /// （aspect_ratio、resolution、negative_prompt、seed、format、params）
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

// MARK: - 历史记录与提示词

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
    var inferenceMs: Int? = nil
    /// 发起请求的客户端 Key 名称
    var client: String
}

/// 提示词库里的一条
struct ImagePrompt: Codable, Identifiable, Equatable {
    var id: String
    var category: String
    var title: String
    var prompt: String
    var negative: String? = nil
    var tags: [String] = []

    init(id: String, category: String, title: String, prompt: String, negative: String? = nil, tags: [String] = []) {
        self.id = id
        self.category = category
        self.title = title
        self.prompt = prompt
        self.negative = negative
        self.tags = tags
    }

    private enum CodingKeys: String, CodingKey { case id, category, title, prompt, negative, tags }

    // 提示词库文件里 negative 和 tags 可能缺省
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        category = try container.decode(String.self, forKey: .category)
        title = try container.decode(String.self, forKey: .title)
        prompt = try container.decode(String.self, forKey: .prompt)
        negative = try container.decodeIfPresent(String.self, forKey: .negative)
        tags = try container.decodeIfPresent([String].self, forKey: .tags) ?? []
    }
}

struct ImagePromptCategory: Codable, Equatable {
    var id: String
    var name: String
}
