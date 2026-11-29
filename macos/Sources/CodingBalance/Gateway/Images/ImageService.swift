import Foundation

/// 生图服务里与网络无关的部分：模型目录的合并与缓存、请求校验、落盘、历史、提示词库。
/// 「某一家怎么调」在适配器里，「怎么发」在 GatewayEngine 里，这一层两者都不知道。
///
/// 文件都在应用数据目录下：
///   images/             默认的图片保存目录
///   image-history.json  最近 60 条生成记录
///   image-prompts.json  用户自己添加的提示词
final class ImageService: @unchecked Sendable {
    struct PromptLibrary: Codable {
        var categories: [ImagePromptCategory]
        var negativeCommon: String
        var items: [ImagePrompt]
    }

    enum ValidationError: LocalizedError {
        case emptyPrompt
        case offline(String)

        var errorDescription: String? {
            switch self {
            case .emptyPrompt: return "prompt 不能为空"
            case .offline(let model): return "模型 \(model) 当前离线"
            }
        }
    }

    let dataDirectory: URL
    /// 默认的图片保存目录
    let imagesDirectory: URL

    private let historyURL: URL
    private let customPromptsURL: URL
    /// 工作台静态页的根目录；提示词库随它一起打包
    let webRoot: URL?
    private let builtinPromptsURL: URL?
    private let lock = NSLock()
    private var catalogByProvider: [ProviderKind: (specs: [ImageModelSpec], loadedAt: Date)] = [:]
    private var historyItems: [ImageHistoryItem]
    private var customPrompts: [ImagePrompt]
    private var builtinPrompts: PromptLibrary

    static let catalogTTL: TimeInterval = 5 * 60
    static let historyLimit = 60
    /// 提示词库随工作台静态页一起打包
    static let builtinPromptsPath = "prompts.json"

    init(dataDirectory: URL, webRoot: URL? = nil) {
        self.dataDirectory = dataDirectory
        imagesDirectory = dataDirectory.appendingPathComponent("images", isDirectory: true)
        historyURL = dataDirectory.appendingPathComponent("image-history.json")
        customPromptsURL = dataDirectory.appendingPathComponent("image-prompts.json")
        self.webRoot = webRoot?.standardizedFileURL
        builtinPromptsURL = self.webRoot?.appendingPathComponent(Self.builtinPromptsPath)
        try? FileManager.default.createDirectory(at: imagesDirectory, withIntermediateDirectories: true)

        let emptyHistory = ImageHistoryFile(items: [])
        historyItems = (try? Data(contentsOf: historyURL))
            .flatMap { try? Self.decoder.decode(ImageHistoryFile.self, from: $0) }?.items ?? emptyHistory.items
        let emptyPrompts = ImagePromptFile(items: [])
        customPrompts = (try? Data(contentsOf: customPromptsURL))
            .flatMap { try? Self.decoder.decode(ImagePromptFile.self, from: $0) }?.items ?? emptyPrompts.items
        builtinPrompts = builtinPromptsURL
            .flatMap { try? Data(contentsOf: $0) }
            .flatMap { try? Self.decoder.decode(PromptLibrary.self, from: $0) }
            ?? PromptLibrary(categories: [], negativeCommon: "", items: [])
    }

    // MARK: 模型目录

    /// 某家目录的缓存；没有或过期返回 nil
    func cachedSpecs(for provider: ProviderKind, now: Date = Date()) -> [ImageModelSpec]? {
        lock.lock()
        defer { lock.unlock() }
        guard let entry = catalogByProvider[provider], now.timeIntervalSince(entry.loadedAt) < Self.catalogTTL else { return nil }
        return entry.specs
    }

    func store(_ specs: [ImageModelSpec], for provider: ProviderKind) {
        lock.lock()
        catalogByProvider[provider] = (specs, Date())
        lock.unlock()
    }

    func invalidateCatalog() {
        lock.lock()
        catalogByProvider.removeAll()
        lock.unlock()
    }

    /// 合并后的目录，按给出的供应商顺序排列
    func catalog(order: [ProviderKind]) -> [ImageModelSpec] {
        lock.lock()
        defer { lock.unlock() }
        return order.compactMap { catalogByProvider[$0]?.specs }.flatMap { $0 }
    }

    /// 按模型名找能力描述。
    /// 不填：取推荐的默认模型，没有推荐就取第一个。带「供应商/」前缀：只在这一家里找。
    /// 不带前缀：哪家有这个名字就归哪家，多家都有取目录里排在前面的
    static func resolve(_ model: String?, in specs: [ImageModelSpec]) -> ImageModelSpec? {
        guard let model, !model.isEmpty else {
            return specs.first(where: \.recommended) ?? specs.first
        }
        if let forced = ModelRouting.providerPrefix(of: model) {
            return specs.first { $0.provider == forced.provider && $0.model.caseInsensitiveCompare(forced.model) == .orderedSame }
        }
        return specs.first { $0.model.caseInsensitiveCompare(model) == .orderedSame }
    }

    // MARK: 请求校验

    /// 按模型能力整理请求：越界的值拉回默认，不支持的字段去掉。返回可以直接交给适配器的请求
    static func normalize(_ request: ImageRequest, spec: ImageModelSpec) throws -> ImageRequest {
        let prompt = request.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { throw ValidationError.emptyPrompt }
        guard !spec.offline else { throw ValidationError.offline(spec.ref) }
        var result = request
        result.prompt = String(prompt.prefix(max(1, spec.promptLimit)))
        result.count = min(max(1, request.count), max(1, spec.maxVariants))

        switch spec.sizing {
        case .tiered(let aspects, let tiers, let defaultAspect, let defaultTier):
            result.aspectRatio = pick(request.aspectRatio, from: aspects) ?? defaultAspect ?? aspects.first
            result.resolution = pick(request.resolution, from: tiers) ?? defaultTier ?? tiers.first
            result.width = nil
            result.height = nil
        case .aspect(let ratios, let defaultRatio):
            result.aspectRatio = pick(request.aspectRatio, from: ratios) ?? defaultRatio ?? ratios.first
            result.resolution = nil
            result.width = nil
            result.height = nil
        case .pixel(let minSide, let maxSide, let divisor, let defaultWidth, let defaultHeight):
            result.width = snap(request.width ?? defaultWidth, minSide: minSide, maxSide: maxSide, divisor: divisor)
            result.height = snap(request.height ?? defaultHeight, minSide: minSide, maxSide: maxSide, divisor: divisor)
            result.aspectRatio = nil
            result.resolution = nil
        case .freeform:
            break
        }

        // nil 表示这家不约束质量，原样交给上游
        if let allowed = spec.qualities {
            result.quality = pick(request.quality, from: allowed)
        }
        if !spec.supportsNegativePrompt
            || request.negativePrompt?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true {
            result.negativePrompt = nil
        }
        if !spec.supportsSeed { result.seed = nil }
        // 适配器建议的默认参数：请求里没给的才补
        for (key, value) in spec.defaultParams ?? [:] where request.params[key] == nil {
            result.params[key] = value.value
        }
        if let format = request.format?.lowercased(), ["png", "jpeg", "webp"].contains(format) {
            result.format = format
        } else {
            result.format = nil
        }
        return result
    }

    private static func pick(_ value: String?, from allowed: [String]) -> String? {
        guard let value else { return nil }
        return allowed.first { $0.caseInsensitiveCompare(value) == .orderedSame }
    }

    private static func snap(_ value: Int, minSide: Int, maxSide: Int, divisor: Int) -> Int {
        let step = max(1, divisor)
        return min(maxSide, max(minSide, (value / step) * step))
    }

    // MARK: 落盘与历史

    /// 把结果写盘并记入历史。saveDirectory 为空或不是绝对路径时存默认目录。
    /// 只有存在默认目录里的文件会在记录被清理或删除时一并删除
    func record(_ result: ImageResult, request: ImageRequest, spec: ImageModelSpec,
                account: String, client: String) throws -> ImageHistoryItem {
        var outDirectory = imagesDirectory
        if let save = request.saveDirectory, save.hasPrefix("/") {
            outDirectory = URL(fileURLWithPath: save, isDirectory: true)
        }
        try FileManager.default.createDirectory(at: outDirectory, withIntermediateDirectories: true)

        let id = UUID().uuidString.lowercased()
        let ext = ImageFormat.fileExtension(result.format)
        var files: [String] = []
        for (index, image) in result.images.enumerated() {
            let name = result.images.count > 1 ? "\(id)-\(index + 1).\(ext)" : "\(id).\(ext)"
            let url = outDirectory.appendingPathComponent(name)
            try image.write(to: url, options: .atomic)
            files.append(url.path)
        }
        let params = request.params
        let item = ImageHistoryItem(
            id: id,
            time: Date(),
            provider: spec.provider.rawValue,
            account: account,
            model: spec.ref,
            prompt: request.prompt,
            negativePrompt: request.negativePrompt,
            aspectRatio: request.aspectRatio,
            resolution: request.resolution,
            width: request.width,
            height: request.height,
            quality: request.quality,
            format: result.format,
            count: result.images.count,
            seed: result.seed ?? request.seed,
            paramsJSON: params.isEmpty ? nil
                : (try? JSONSerialization.data(withJSONObject: params)).map { String(decoding: $0, as: UTF8.self) },
            files: files,
            images: files.filter(isDefaultDirectoryFile).map { "/images/" + URL(fileURLWithPath: $0).lastPathComponent },
            inferenceMs: result.inferenceMs,
            client: client)

        lock.lock()
        defer { lock.unlock() }
        historyItems.insert(item, at: 0)
        while historyItems.count > Self.historyLimit {
            removeDefaultDirectoryFiles(of: historyItems.removeLast())
        }
        persistHistory()
        return item
    }

    func history() -> [ImageHistoryItem] {
        lock.lock()
        defer { lock.unlock() }
        return historyItems
    }

    /// 删除一条记录，连同默认目录里的文件。不是默认目录里的文件不动
    func deleteHistory(id: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let index = historyItems.firstIndex(where: { $0.id == id }) else { return false }
        let removed = historyItems.remove(at: index)
        removeDefaultDirectoryFiles(of: removed)
        persistHistory()
        return true
    }

    private func removeDefaultDirectoryFiles(of item: ImageHistoryItem) {
        for path in item.files where isDefaultDirectoryFile(path) {
            try? FileManager.default.removeItem(atPath: path)
        }
    }

    private func isDefaultDirectoryFile(_ path: String) -> Bool {
        URL(fileURLWithPath: path).deletingLastPathComponent().standardizedFileURL == imagesDirectory.standardizedFileURL
    }

    private func persistHistory() {
        guard let data = try? Self.encoder.encode(ImageHistoryFile(items: historyItems)) else { return }
        try? data.write(to: historyURL, options: .atomic)
    }

    // MARK: 提示词库

    func promptLibrary() -> PromptLibrary {
        lock.lock()
        defer { lock.unlock() }
        return PromptLibrary(categories: builtinPrompts.categories,
                             negativeCommon: builtinPrompts.negativeCommon,
                             items: builtinPrompts.items + customPrompts)
    }

    func addPrompt(title: String, prompt: String, negative: String?) -> ImagePrompt {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let item = ImagePrompt(id: "c_\(UUID().uuidString.prefix(8).lowercased())",
                               category: "custom",
                               title: String(trimmedTitle.prefix(60)),
                               prompt: String(trimmedPrompt.prefix(2000)),
                               negative: negative?.trimmingCharacters(in: .whitespacesAndNewlines),
                               tags: [])
        guard !trimmedTitle.isEmpty, !trimmedPrompt.isEmpty else { return item }
        lock.lock()
        defer { lock.unlock() }
        customPrompts.append(item)
        if let data = try? Self.encoder.encode(ImagePromptFile(items: customPrompts)) {
            try? data.write(to: customPromptsURL, options: .atomic)
        }
        return item
    }

    /// 只能删除用户自己添加的
    func deletePrompt(id: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let index = customPrompts.firstIndex(where: { $0.id == id }) else { return false }
        customPrompts.remove(at: index)
        if let data = try? Self.encoder.encode(ImagePromptFile(items: customPrompts)) {
            try? data.write(to: customPromptsURL, options: .atomic)
        }
        return true
    }

    // MARK: 内部

    private struct ImageHistoryFile: Codable { var items: [ImageHistoryItem] }
    private struct ImagePromptFile: Codable { var items: [ImagePrompt] }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}
