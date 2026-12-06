import Foundation

/// 生图服务里与网络无关的部分：模型目录的合并与缓存、请求校验、落盘、历史、提示词库。
/// 「某一家怎么调」在适配器里，「怎么发」在 GatewayEngine 里，这一层两者都不知道。
///
/// 文件都在应用数据目录下：
///   images/                      默认的图片保存目录（生成的图，以及引用图留下的副本）
///   image-history.json           最近 500 条生成记录
///   image-prompts.json           用户自己添加的提示词
///   image-prompt-favorites.json  用户收藏的提示词 id
///   image-prompt-library/        应用里更新过的提示词库：library.json、thumbs/（缩略图）、originals/（看过的原图）
final class ImageService: @unchecked Sendable {
    enum ValidationError: LocalizedError {
        case emptyPrompt
        case offline(String)
        case referencesUnsupported(String)
        case tooManyReferences(limit: Int, count: Int)
        case autoAspectUnsupported

        var errorDescription: String? {
            switch self {
            case .emptyPrompt: return "prompt 不能为空"
            case .offline(let model): return "模型 \(model) 当前离线"
            case .referencesUnsupported(let model):
                return "模型 \(model) 不支持引用图。能带的模型见 /v1/images/models 里带 references 的"
            case .tooManyReferences(let limit, let count): return "引用图最多 \(limit) 张，传了 \(count) 张"
            case .autoAspectUnsupported: return "这个模型带引用图时不能沿用首图的宽高比，请指定宽高比"
            }
        }
    }

    let dataDirectory: URL
    /// 默认的图片保存目录
    let imagesDirectory: URL

    private let historyURL: URL
    private let customPromptsURL: URL
    private let favoritesURL: URL
    /// 工作台静态页的根目录；提示词库随它一起打包
    let webRoot: URL?
    private let bundledPromptsURL: URL?
    private let lock = NSLock()
    private var catalogByProvider: [ProviderKind: (specs: [ImageModelSpec], loadedAt: Date)] = [:]
    private var historyItems: [ImageHistoryItem]
    private var customPrompts: [ImagePrompt]
    private var favoriteIDs: Set<String>
    /// 随应用打包的提示词库：精选预设、案例库与写法模板
    private var bundledLibrary: ImagePromptLibrary
    /// 在应用里从各处更新进来的那一份；它比随应用打包的新时生效
    private var importedLibrary: ImagePromptLibrary?
    /// 更新任务。默认的不走代理，由 GatewayEngine 换成带网络代理的
    private var promptUpdater: ImagePromptUpdater = ImagePromptUpdater()
    /// 应用里更新的提示词库放在这里
    let promptLibraryDirectory: URL

    static let catalogTTL: TimeInterval = 5 * 60
    static let historyLimit = 500
    /// 提示词库随工作台静态页一起打包
    static let builtinPromptsPath = "prompts.json"

    init(dataDirectory: URL, webRoot: URL? = nil) {
        self.dataDirectory = dataDirectory
        imagesDirectory = dataDirectory.appendingPathComponent("images", isDirectory: true)
        historyURL = dataDirectory.appendingPathComponent("image-history.json")
        customPromptsURL = dataDirectory.appendingPathComponent("image-prompts.json")
        favoritesURL = dataDirectory.appendingPathComponent("image-prompt-favorites.json")
        self.webRoot = webRoot?.standardizedFileURL
        promptLibraryDirectory = dataDirectory.appendingPathComponent("image-prompt-library", isDirectory: true)
        bundledPromptsURL = self.webRoot?.appendingPathComponent(Self.builtinPromptsPath)
        try? FileManager.default.createDirectory(at: imagesDirectory, withIntermediateDirectories: true)

        let emptyHistory = ImageHistoryFile(items: [])
        let loadedHistory = (try? Data(contentsOf: historyURL))
            .flatMap { try? Self.decoder.decode(ImageHistoryFile.self, from: $0) }?.items ?? emptyHistory.items
        // 上次退出时还在后台生成的任务不会有结果了：标成失败，界面不用一直转圈。有变化才落盘（落盘在 init 末尾做，
        // 那时所有存储属性才初始化完）
        var interrupted = false
        historyItems = loadedHistory.map { item in
            guard item.isRunning else { return item }
            interrupted = true
            var fixed = item
            fixed.status = "failed"
            fixed.error = "任务被中断：网关重启了，这次没有生成结果"
            return fixed
        }
        let emptyPrompts = ImagePromptFile(items: [])
        customPrompts = (try? Data(contentsOf: customPromptsURL))
            .flatMap { try? Self.decoder.decode(ImagePromptFile.self, from: $0) }?.items ?? emptyPrompts.items
        favoriteIDs = Set((try? Data(contentsOf: favoritesURL)).flatMap { try? Self.decoder.decode([String].self, from: $0) } ?? [])
        bundledLibrary = bundledPromptsURL
            .flatMap { try? Data(contentsOf: $0) }
            .flatMap { try? Self.decoder.decode(ImagePromptLibrary.self, from: $0) }
            ?? ImagePromptLibrary()
        importedLibrary = ImagePromptLibraryStore(directory: promptLibraryDirectory).load()
        promptUpdater.onFinished = { [weak self] library in self?.replaceImportedLibrary(library) }
        if interrupted { persistHistory() }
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

        // 引用图：能带几张、能不能带都是明确的事。不悄悄丢掉多出来的图，免得花了钱才发现没用上
        result.references = []
        guard !request.references.isEmpty else { return result }
        if let capability = spec.references {
            guard capability.isSupported else { throw ValidationError.referencesUnsupported(spec.ref) }
            guard request.references.count <= capability.limit else {
                throw ValidationError.tooManyReferences(limit: capability.limit, count: request.references.count)
            }
            result.references = request.references.map { reference in
                var reference = reference
                if capability.strength, let strength = reference.strength {
                    reference.strength = min(max(strength, 0), 1)
                } else {
                    reference.strength = nil
                }
                return reference
            }
        } else {
            // 这家没有声明能力：原样交给上游判断
            result.references = request.references
        }
        // 带引用图时可以写 auto：沿用首张图的宽高比。只有承接的模型支持才放行
        if request.aspectRatio?.lowercased() == "auto" {
            guard spec.references?.autoAspect == true else { throw ValidationError.autoAspectUnsupported }
            result.aspectRatio = "auto"
            result.width = nil
            result.height = nil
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

    /// 把结果写盘并组装成一条记录（不进历史）。saveDirectory 为空或不是绝对路径时存默认目录。
    /// 只有存在默认目录里的文件会在记录被清理或删除时一并删除
    private func makeRecord(id: String, time: Date, result: ImageResult, request: ImageRequest,
                            spec: ImageModelSpec, account: String, client: String) throws -> ImageHistoryItem {
        var outDirectory = imagesDirectory
        if let save = request.saveDirectory, save.hasPrefix("/") {
            outDirectory = URL(fileURLWithPath: save, isDirectory: true)
        }
        try FileManager.default.createDirectory(at: outDirectory, withIntermediateDirectories: true)

        let ext = ImageFormat.fileExtension(result.format)
        func name(_ index: Int) -> String { result.images.count > 1 ? "\(id)-\(index + 1).\(ext)" : "\(id).\(ext)" }
        var files: [String] = []
        for (index, image) in result.images.enumerated() {
            let url = outDirectory.appendingPathComponent(name(index))
            try image.write(to: url, options: .atomic)
            files.append(url.path)
        }
        // 存到其他目录时往默认目录补一份同名副本：工作台缩略图只能读默认目录。
        // 原图仍以 save_dir 里的为准，副本随记录删除/裁剪一并清理
        var copies: [String] = []
        if !files.isEmpty, !isDefaultDirectoryFile(files[0]) {
            for (index, image) in result.images.enumerated() {
                let url = imagesDirectory.appendingPathComponent(name(index))
                try? image.write(to: url, options: .atomic)
                copies.append(url.path)
            }
        }
        // 字节形式的引用图也留一份在默认目录：历史回填、再拿它当引用图都靠这份。网址形式的原样记下地址
        var references: [ImageReferenceRecord] = []
        for (index, reference) in request.references.enumerated() {
            if let data = reference.data {
                let url = imagesDirectory.appendingPathComponent("\(id)-ref-\(index + 1).\(ImageFormat.fileExtension(reference.format ?? "png"))")
                guard (try? data.write(to: url, options: .atomic)) != nil else { continue }
                references.append(ImageReferenceRecord(image: "/images/" + url.lastPathComponent, strength: reference.strength))
            } else if case .url(let remote) = reference.source {
                references.append(ImageReferenceRecord(image: remote.absoluteString, strength: reference.strength))
            }
        }
        let params = request.params
        return ImageHistoryItem(
            id: id,
            time: time,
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
            images: copies.isEmpty
                ? files.filter(isDefaultDirectoryFile).map { "/images/" + URL(fileURLWithPath: $0).lastPathComponent }
                : copies.map { "/images/" + URL(fileURLWithPath: $0).lastPathComponent },
            copies: copies.isEmpty ? nil : copies,
            references: references.isEmpty ? nil : references,
            inferenceMs: result.inferenceMs,
            client: client)
    }

    /// 同步路径（OpenAI 接口、MCP 后台任务收尾）：生成完成后写盘、记入历史
    func record(_ result: ImageResult, request: ImageRequest, spec: ImageModelSpec,
                account: String, client: String) throws -> ImageHistoryItem {
        let item = try makeRecord(id: UUID().uuidString.lowercased(), time: Date(),
                                  result: result, request: request, spec: spec, account: account, client: client)
        lock.lock()
        defer { lock.unlock() }
        historyItems.insert(item, at: 0)
        while historyItems.count > Self.historyLimit {
            removeDefaultDirectoryFiles(of: historyItems.removeLast())
        }
        persistHistory()
        return item
    }

    // MARK: 后台生成（工作台的异步提交）

    /// 提交时先记一条「生成中」的记录，马上回给工作台；生成在后台继续，结束时由 complete/fail 更新这条。
    /// 此刻还不知道最终会用哪个模型与账户，先按请求里写的展示
    func beginGeneration(request: ImageRequest, client: String) -> ImageHistoryItem {
        let item = ImageHistoryItem(
            id: UUID().uuidString.lowercased(),
            time: Date(),
            provider: request.model.flatMap { ModelRouting.providerPrefix(of: $0)?.provider.rawValue } ?? "",
            account: "",
            model: request.model ?? "",
            prompt: request.prompt,
            negativePrompt: request.negativePrompt,
            aspectRatio: request.aspectRatio,
            resolution: request.resolution,
            width: request.width,
            height: request.height,
            quality: request.quality,
            format: request.format ?? "png",
            count: request.count,
            seed: request.seed,
            paramsJSON: nil,
            files: [],
            images: [],
            references: nil,
            inferenceMs: nil,
            client: client,
            status: "running")

        lock.lock()
        defer { lock.unlock() }
        historyItems.insert(item, at: 0)
        while historyItems.count > Self.historyLimit {
            removeDefaultDirectoryFiles(of: historyItems.removeLast())
        }
        persistHistory()
        return item
    }

    /// 后台生成完成：写盘，把「生成中」的记录换成正式的。记录已被删掉（或已不是挂起状态）时不写盘，返回 nil
    func completeGeneration(id: String, result: ImageResult, request: ImageRequest,
                            spec: ImageModelSpec, account: String) throws -> ImageHistoryItem? {
        lock.lock()
        let pending = historyItems.first { $0.id == id }
        lock.unlock()
        guard let pending, pending.isRunning else { return nil }
        let item = try makeRecord(id: id, time: pending.time, result: result, request: request,
                                  spec: spec, account: account, client: pending.client)
        lock.lock()
        defer { lock.unlock() }
        guard let index = historyItems.firstIndex(where: { $0.id == id }), historyItems[index].isRunning else {
            // 记录在写盘期间被删掉了：文件没有归宿，一并清掉
            removeDefaultDirectoryFiles(of: item)
            for path in item.files where !isDefaultDirectoryFile(path) {
                try? FileManager.default.removeItem(atPath: path)
            }
            return nil
        }
        historyItems[index] = item
        persistHistory()
        return item
    }

    /// 后台生成失败：把原因记进这条记录，界面据此提示。记录已被删掉（或已不是挂起状态）时不动
    @discardableResult
    func failGeneration(id: String, message: String) -> ImageHistoryItem? {
        lock.lock()
        defer { lock.unlock() }
        guard let index = historyItems.firstIndex(where: { $0.id == id }), historyItems[index].isRunning else { return nil }
        historyItems[index].status = "failed"
        historyItems[index].error = message
        persistHistory()
        return historyItems[index]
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
        for path in item.copies ?? [] {
            try? FileManager.default.removeItem(atPath: path)
        }
        for reference in item.references ?? [] where reference.image.hasPrefix("/images/") {
            // 只删默认目录里、文件名正常的：记录是自己写的，这里只是防止路径被改坏
            let name = String(reference.image.dropFirst("/images/".count))
            guard !name.isEmpty, !name.contains("/"), !name.contains("..") else { continue }
            try? FileManager.default.removeItem(at: imagesDirectory.appendingPathComponent(name))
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

    /// 生效的那一份：应用里导入的比随应用打包的新时用它，否则用随应用打包的
    private var effectiveLibrary: ImagePromptLibrary {
        ImagePromptLibraryBuilder.newer(importedLibrary, bundledLibrary)
    }

    /// 提示词库，加上用户自己添加的
    func promptLibrary() -> ImagePromptLibrary {
        lock.lock()
        defer { lock.unlock() }
        var library = effectiveLibrary
        library.items += customPrompts
        return library
    }

    func favorites() -> Set<String> {
        lock.lock()
        defer { lock.unlock() }
        return favoriteIDs
    }

    /// 收藏或取消收藏一条提示词。只能收藏库里有的
    @discardableResult
    func setFavorite(id: String, on: Bool) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard effectiveLibrary.items.contains(where: { $0.id == id }) || customPrompts.contains(where: { $0.id == id }) else {
            return false
        }
        if on { favoriteIDs.insert(id) } else { favoriteIDs.remove(id) }
        persistFavorites()
        return true
    }

    // MARK: 提示词库的更新

    /// 换一个更新任务。网关启动时用，带上应用里设置的网络代理
    func installPromptUpdater(_ updater: ImagePromptUpdater) {
        lock.lock()
        promptUpdater = updater
        lock.unlock()
        updater.onFinished = { [weak self] library in self?.replaceImportedLibrary(library) }
    }

    func promptUpdateStatus() -> ImagePromptUpdater.Status {
        promptUpdater.status()
    }

    /// 从各个来源拉一遍最新的。已经在更新时不动，把进度回出去
    func updatePromptLibrary() -> ImagePromptUpdater.Status {
        lock.lock()
        let bundled = bundledLibrary
        let previous = importedLibrary
        lock.unlock()
        return promptUpdater.start(bundled: bundled, previous: previous, directory: promptLibraryDirectory)
    }

    /// 更新完的新库换进来。要锁着做，别盖掉这中间加进来的自己添加的提示词
    private func replaceImportedLibrary(_ library: ImagePromptLibrary) {
        lock.lock()
        importedLibrary = library
        lock.unlock()
    }

    /// 取一条提示词的原图，给站内地址。只认库里有的
    func promptOriginal(id: String) async -> Result<(url: String, width: Int, height: Int), Error> {
        guard let item = promptLibrary().items.first(where: { $0.id == id }) else {
            return .failure(ImagePromptUpdater.Failure.promptNotFound)
        }
        let store = ImagePromptLibraryStore(directory: promptLibraryDirectory)
        return await promptUpdater.original(for: item, directory: store.directory)
    }

    /// 按关键词、分类、收藏找提示词
    func searchPrompts(_ query: ImagePromptSearch.Query) -> [ImagePromptSearch.Hit] {
        let library = promptLibrary()
        return ImagePromptSearch.search(library.items, library: library, favorites: favorites(), query: query)
    }

    /// 一条提示词的详情：相似提示词与这类画面的写法指南
    func promptDetail(id: String) -> (item: ImagePrompt, similar: [ImagePrompt], templates: [ImagePromptTemplate])? {
        let library = promptLibrary()
        guard let item = library.items.first(where: { $0.id == id }) else { return nil }
        return (item, ImagePromptSearch.similar(item, in: library.items),
                ImagePromptSearch.templates(for: item, in: library))
    }

    func addPrompt(title: String, prompt: String, negative: String?, tags: [String] = []) -> ImagePrompt {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        var item = ImagePrompt(id: "c_\(UUID().uuidString.prefix(8).lowercased())",
                               category: "custom",
                               title: String(trimmedTitle.prefix(60)),
                               prompt: String(trimmedPrompt.prefix(10_000)),
                               negative: negative?.trimmingCharacters(in: .whitespacesAndNewlines),
                               tags: tags.map { String($0.trimmingCharacters(in: .whitespaces).prefix(24)) }.filter { !$0.isEmpty })
        item.source = "custom"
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
        if favoriteIDs.remove(id) != nil { persistFavorites() }
        return true
    }

    private func persistFavorites() {
        guard let data = try? Self.encoder.encode(favoriteIDs.sorted()) else { return }
        try? data.write(to: favoritesURL, options: .atomic)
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
