import XCTest
@testable import CodingBalance

/// 生图服务里与网络无关的部分：定位模型、按能力校验、落盘、历史、提示词库
final class ImageServiceTests: XCTestCase {
    private var directory: URL!
    private var service: ImageService!

    override func setUpWithError() throws {
        directory = temporaryDirectory()
        service = ImageService(dataDirectory: directory)
    }

    private func spec(_ model: String = "m", provider: ProviderKind = .venice,
                      sizing: ImageSizing = .tiered(aspects: ["1:1", "16:9"], tiers: ["1K", "2K"], defaultAspect: "1:1", defaultTier: "1K"),
                      recommended: Bool = false) -> ImageModelSpec {
        ImageModelSpec(provider: provider, model: model, name: model, sizing: sizing, qualities: ["low", "high"],
                       supportsNegativePrompt: true, supportsSeed: true, maxVariants: 4, promptLimit: 10,
                       recommended: recommended)
    }

    private func result(_ count: Int = 1, format: String = "png") -> ImageResult {
        ImageResult(images: (0..<count).map { _ in ImageFixtures.pngData }, format: format, seed: 3, inferenceMs: 88)
    }

    // MARK: 定位模型

    func testResolvePicksRecommendedThenPrefixedThenBare() {
        let specs = [spec("alpha", provider: .ark), spec("beta", recommended: true), spec("gamma"), spec("alpha")]
        XCTAssertEqual(ImageService.resolve(nil, in: specs)?.model, "beta", "不填用推荐的")
        XCTAssertEqual(ImageService.resolve("", in: specs)?.model, "beta")
        XCTAssertEqual(ImageService.resolve("Ark/Alpha", in: specs)?.model, "alpha", "带前缀只在这一家找，且不分大小写")
        XCTAssertEqual(ImageService.resolve("ark/nope", in: specs), nil)
        XCTAssertEqual(ImageService.resolve("alpha", in: specs)?.provider, .ark, "不带前缀：目录里排在前面的那家")
        XCTAssertEqual(ImageService.resolve("GAMMA", in: specs)?.model, "gamma")
        XCTAssertNil(ImageService.resolve("nope", in: specs))
        XCTAssertNil(ImageService.resolve(nil, in: []), "没有推荐时取第一个；空目录没有")
        XCTAssertEqual(ImageService.resolve(nil, in: [spec("only")])?.model, "only")
    }

    // MARK: 校验

    func testNormalizeAppliesModelCapabilities() throws {
        var request = ImageRequest(prompt: "  a cat  ")
        request.aspectRatio = "7:3"
        request.resolution = "2K"
        request.quality = "HIGH"
        request.count = 99
        request.seed = -0 + 5
        request.format = "PNG"
        let normalized = try ImageService.normalize(request, spec: spec())
        XCTAssertEqual(normalized.prompt, "a cat", "去掉首尾空白")
        XCTAssertEqual(normalized.aspectRatio, "1:1", "不支持的比例回到默认")
        XCTAssertEqual(normalized.resolution, "2K")
        XCTAssertEqual(normalized.quality, "high", "统一成小写")
        XCTAssertEqual(normalized.count, 4, "不超过模型上限")
        XCTAssertEqual(normalized.format, "png")
        XCTAssertNil(normalized.width)
    }

    func testNormalizeDropsWhatModelDoesNotSupport() throws {
        let basic = ImageModelSpec(provider: .ark, model: "m", name: "m", sizing: .freeform, maxVariants: 2, promptLimit: 500)
        var request = ImageRequest(prompt: "x")
        request.negativePrompt = "dog"
        request.quality = "high"
        request.seed = 1
        request.count = 5
        request.format = "gif"
        request.width = 640
        var normalized = try ImageService.normalize(request, spec: basic)
        XCTAssertNil(normalized.negativePrompt)
        XCTAssertEqual(normalized.quality, "high", "能力未知的模型：质量原样交给上游判断")
        var explicit = basic
        explicit.qualities = []
        normalized = try ImageService.normalize(request, spec: explicit)
        XCTAssertNil(normalized.quality, "明确不支持质量的模型不传质量")
        XCTAssertNil(normalized.seed)
        XCTAssertNil(normalized.format, "不认识的格式交给适配器决定")
        XCTAssertEqual(normalized.count, 2)
        XCTAssertEqual(normalized.width, 640, "不约束尺寸的模式原样保留")
    }

    func testNormalizePixelModelSnapsToDivisor() throws {
        let pixel = spec(sizing: .pixel(minSide: 256, maxSide: 1280, divisor: 8, defaultWidth: 1024, defaultHeight: 1024))
        var request = ImageRequest(prompt: "x")
        request.width = 1001
        let normalized = try ImageService.normalize(request, spec: pixel)
        XCTAssertEqual(normalized.width, 1000)
        XCTAssertEqual(normalized.height, 1024, "没给的高回到默认")
        XCTAssertNil(normalized.aspectRatio)
    }

    func testNormalizeFillsAdapterDefaultsUnlessRequestOverrides() throws {
        var withDefaults = spec()
        withDefaults.defaultParams = ["hide_watermark": .bool(true), "steps": .int(20)]
        var request = ImageRequest(prompt: "x")
        request.params = ["steps": 30]
        let filled = try ImageService.normalize(request, spec: withDefaults)
        XCTAssertEqual(filled.params["hide_watermark"] as? Bool, true, "没给的补上默认值")
        XCTAssertEqual(filled.params["steps"] as? Int, 30, "请求里给了就以请求为准")
        let plain = try ImageService.normalize(ImageRequest(prompt: "x"), spec: spec())
        XCTAssertTrue(plain.params.isEmpty, "没有默认参数的模型不凭空加参数")
    }

    func testJSONScalarRoundTrips() throws {
        let values: [String: JSONScalar] = ["a": .bool(true), "b": .int(3), "c": .double(1.5), "d": .string("x")]
        let data = try JSONEncoder().encode(values)
        // 编码成普通的 JSON 值（不是带类型标签的包装），键序不作要求
        XCTAssertEqual(try JSONSerialization.jsonObject(with: data) as? NSDictionary,
                       ["a": true, "b": 3, "c": 1.5, "d": "x"] as NSDictionary)
        XCTAssertEqual(try JSONDecoder().decode([String: JSONScalar].self, from: data), values)
        XCTAssertTrue(values["a"]!.value is Bool)
    }

    func testNormalizeTruncatesPromptAndRejectsBadInput() {
        var long = ImageRequest(prompt: String(repeating: "字", count: 50))
        XCTAssertEqual(try ImageService.normalize(long, spec: spec()).prompt.count, 10)
        long.prompt = "   "
        XCTAssertThrowsError(try ImageService.normalize(long, spec: spec()))
        var offline = spec("dead")
        offline.offline = true
        XCTAssertThrowsError(try ImageService.normalize(ImageRequest(prompt: "x"), spec: offline)) { error in
            XCTAssertTrue(error is ImageService.ValidationError)
        }
    }

    // MARK: 目录缓存

    func testCatalogCacheExpiresAndMergesInOrder() {
        XCTAssertNil(service.cachedSpecs(for: .venice))
        service.store([spec("v1", provider: .venice)], for: .venice)
        service.store([spec("a1", provider: .ark)], for: .ark)
        XCTAssertEqual(service.cachedSpecs(for: .venice)?.map(\.model), ["v1"])
        XCTAssertEqual(service.catalog(order: [.ark, .venice]).map(\.model), ["a1", "v1"], "按给出的供应商顺序合并")
        XCTAssertNil(service.cachedSpecs(for: .venice, now: Date().addingTimeInterval(ImageService.catalogTTL + 1)))
        service.invalidateCatalog()
        XCTAssertTrue(service.catalog(order: [.ark, .venice]).isEmpty)
    }

    // MARK: 落盘与历史

    func testRecordWritesFilesAndKeepsNewestFirst() throws {
        let first = try service.record(result(2), request: ImageRequest(prompt: "first"), spec: spec("m"), account: "甲", client: "ZCode")
        let second = try service.record(result(), request: ImageRequest(prompt: "second"), spec: spec("m"), account: "乙", client: "Web")
        XCTAssertEqual(first.files.count, 2)
        XCTAssertEqual(second.files.count, 1)
        for file in first.files + second.files {
            XCTAssertTrue(FileManager.default.fileExists(atPath: file), file)
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: file)), ImageFixtures.pngData)
            XCTAssertTrue(file.hasPrefix(service.imagesDirectory.path + "/"))
        }
        XCTAssertTrue(first.files[0].hasSuffix("-1.png"))
        XCTAssertTrue(first.files[1].hasSuffix("-2.png"))
        XCTAssertEqual(first.images.count, 2, "默认目录里的文件带站内路径，供工作台显示")
        XCTAssertEqual(service.history().map(\.prompt), ["second", "first"], "新的在前")
        XCTAssertEqual(second.client, "Web")
        XCTAssertEqual(second.model, "venice/m")
        XCTAssertEqual(second.inferenceMs, 88)
        XCTAssertEqual(first.count, 2)
    }

    func testRecordHonoursSaveDirectoryAndKeepsItOutOfCleanup() throws {
        var request = ImageRequest(prompt: "x")
        let elsewhere = temporaryDirectory().appendingPathComponent("out", isDirectory: true)
        request.saveDirectory = elsewhere.path
        let item = try service.record(result(), request: request, spec: spec(), account: "a", client: "c")
        XCTAssertEqual(item.files.count, 1)
        XCTAssertTrue(item.files[0].hasPrefix(elsewhere.path))
        // 另存到别处时默认目录里留一份同名副本：工作台的缩略图只能读默认目录
        let copy = try XCTUnwrap(item.copies?.first)
        XCTAssertTrue(copy.hasPrefix(service.imagesDirectory.path), "副本存在默认目录")
        XCTAssertEqual(item.images, ["/images/" + URL(fileURLWithPath: copy).lastPathComponent])
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: copy)), ImageFixtures.pngData)
        XCTAssertTrue(service.deleteHistory(id: item.id))
        XCTAssertTrue(FileManager.default.fileExists(atPath: item.files[0]), "另存的文件不随记录删除")
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy), "副本随记录一起清理")
    }

    func testHistoryPrunesOldestAndPersists() throws {
        for index in 0..<(ImageService.historyLimit + 5) {
            _ = try service.record(result(), request: ImageRequest(prompt: "p\(index)"), spec: spec(), account: "a", client: "c")
        }
        let history = service.history()
        XCTAssertEqual(history.count, ImageService.historyLimit)
        XCTAssertEqual(history.first?.prompt, "p\(ImageService.historyLimit + 4)", "留下的是最近的")
        XCTAssertTrue(FileManager.default.fileExists(atPath: history.first!.files[0]), "留下来的记录文件还在")
        let pruned = (0..<5).map { "p\($0)" }
        XCTAssertTrue(history.allSatisfy { !pruned.contains($0.prompt) })
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: service.imagesDirectory.path).count, ImageService.historyLimit,
                       "被清理的记录连文件一起删")

        // 另一个实例读到同一份历史
        let reloaded = ImageService(dataDirectory: directory)
        XCTAssertEqual(reloaded.history().map(\.id), history.map(\.id))
        XCTAssertFalse(reloaded.deleteHistory(id: "nope"))
        XCTAssertTrue(reloaded.deleteHistory(id: history[0].id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: history[0].files[0]))
        XCTAssertEqual(service.history().count, ImageService.historyLimit, "两个实例互不影响内存里的副本")
    }

    func testParamsAreRecordedAsJSON() throws {
        var request = ImageRequest(prompt: "x")
        request.params = ["steps": 20, "cfg_scale": 7.5]
        let item = try service.record(result(), request: request, spec: spec(), account: "a", client: "c")
        let params = try JSONSerialization.jsonObject(with: Data((item.paramsJSON ?? "").utf8)) as? [String: Any]
        XCTAssertEqual(params?["steps"] as? Int, 20)
        XCTAssertEqual(params?["cfg_scale"] as? Double, 7.5)
        var plain = ImageRequest(prompt: "x")
        plain.params = [:]
        XCTAssertNil(try service.record(result(), request: plain, spec: spec(), account: "a", client: "c").paramsJSON)
    }

    // MARK: 后台生成（工作台的异步提交）

    func testPendingGenerationLifecycle() throws {
        var request = ImageRequest(prompt: "queued")
        request.aspectRatio = "16:9"
        let pending = service.beginGeneration(request: request, client: "本地工作台")
        XCTAssertTrue(pending.isRunning)
        XCTAssertEqual(pending.status, "running")
        XCTAssertEqual(pending.prompt, "queued")
        XCTAssertEqual(pending.aspectRatio, "16:9")
        XCTAssertTrue(service.history().first?.id == pending.id, "挂起的记录排在最前")
        XCTAssertEqual(pending.files, [], "挂起时还没有文件")

        // 完成：替换的是同一条记录，补上真实的模型、账户与文件
        let done = try service.completeGeneration(id: pending.id, result: result(2), request: request,
                                                  spec: spec("m"), account: "甲")
        let item = try XCTUnwrap(done)
        XCTAssertEqual(item.id, pending.id, "还是原来那条，不是新记录")
        XCTAssertNil(item.status, "完成后回到正常记录")
        XCTAssertNil(item.error)
        XCTAssertEqual(item.model, "venice/m")
        XCTAssertEqual(item.account, "甲")
        XCTAssertEqual(item.files.count, 2)
        XCTAssertEqual(service.history().map(\.prompt), ["queued"], "没有多出新记录")
    }

    func testPendingGenerationFailureRecordsTheReason() throws {
        let pending = service.beginGeneration(request: ImageRequest(prompt: "x"), client: "本地工作台")
        service.failGeneration(id: pending.id, message: "余额不足")
        let item = try XCTUnwrap(service.history().first)
        XCTAssertEqual(item.id, pending.id)
        XCTAssertEqual(item.status, "failed")
        XCTAssertEqual(item.error, "余额不足")
        // 只有挂起状态的记录才接结果：失败之后再 complete 不认
        XCTAssertNil(try service.completeGeneration(id: pending.id, result: result(), request: ImageRequest(prompt: "x"),
                                                    spec: spec(), account: "a"))
        XCTAssertNil(service.failGeneration(id: "nope", message: "x"))
    }

    func testCompletingADeletedPendingWritesNothing() throws {
        var request = ImageRequest(prompt: "x")
        let elsewhere = temporaryDirectory().appendingPathComponent("out-deleted", isDirectory: true)
        request.saveDirectory = elsewhere.path
        let pending = service.beginGeneration(request: request, client: "本地工作台")
        XCTAssertTrue(service.deleteHistory(id: pending.id), "生成中的记录也可以删")
        XCTAssertNil(try service.completeGeneration(id: pending.id, result: result(), request: request,
                                                    spec: spec(), account: "a"), "记录已删：结果没有归宿")
        XCTAssertFalse(FileManager.default.fileExists(atPath: elsewhere.path), "没有写出文件，目录也不会建")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: service.imagesDirectory.path).count, 0)
        XCTAssertEqual(service.history().count, 0)
    }

    func testRestartMarksInterruptedPendingAsFailed() throws {
        let pending = service.beginGeneration(request: ImageRequest(prompt: "stuck"), client: "本地工作台")
        // 另一个实例读到同一份历史：上次没跑完的任务标成失败
        let reloaded = ImageService(dataDirectory: directory)
        let item = try XCTUnwrap(reloaded.history().first { $0.id == pending.id })
        XCTAssertEqual(item.status, "failed")
        XCTAssertNotNil(item.error)
        XCTAssertTrue(reloaded.history().allSatisfy { !$0.isRunning })
        // 再开一个实例：已经是失败的不再动
        let third = ImageService(dataDirectory: directory)
        XCTAssertEqual(third.history().first { $0.id == pending.id }?.error, item.error)
    }

    // MARK: 引用图

    private func reference(_ data: Data = ImageFixtures.pngData, strength: Double? = nil) -> ImageReference {
        var reference = ImageReference(data: data)
        reference.strength = strength
        return reference
    }

    func testNormalizeRejectsReferencesTheModelCannotTake() throws {
        var request = ImageRequest(prompt: "x")
        request.references = [reference()]
        var unsupported = spec()
        unsupported.references = ImageReferenceCapability(limit: 0)
        XCTAssertThrowsError(try ImageService.normalize(request, spec: unsupported)) { error in
            guard case ImageService.ValidationError.referencesUnsupported(let model) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(model, "venice/m")
        }
        var limited = spec()
        limited.references = ImageReferenceCapability(limit: 2)
        request.references = [reference(), reference(), reference()]
        XCTAssertThrowsError(try ImageService.normalize(request, spec: limited)) { error in
            XCTAssertTrue(error.localizedDescription.contains("最多 2 张，传了 3 张"), error.localizedDescription)
        }
        // 没有声明能力的模型：带几张都交给上游判断
        XCTAssertEqual(try ImageService.normalize(request, spec: spec()).references.count, 3)
    }

    func testNormalizeTrimsReferencesToWhatTheModelSupports() throws {
        var capable = spec()
        capable.references = ImageReferenceCapability(limit: 2, strength: true, autoAspect: true)
        var request = ImageRequest(prompt: "x")
        request.references = [reference(strength: 1.8), reference(ImageFixtures.jpegData)]
        request.aspectRatio = "auto"
        let normalized = try ImageService.normalize(request, spec: capable)
        XCTAssertEqual(normalized.references.map(\.strength), [1, nil], "支持的模型带上强度并夹到 0~1；没写的仍然是 nil")
        XCTAssertEqual(normalized.references[1].format, "jpeg")
        XCTAssertEqual(normalized.aspectRatio, "auto", "承接的模型支持时，沿用首图的宽高比")

        var plain = spec()
        plain.references = ImageReferenceCapability(limit: 2)
        request.aspectRatio = "16:9"
        let stripped = try ImageService.normalize(request, spec: plain)
        XCTAssertEqual(stripped.references.map(\.strength), [nil, nil], "不支持强度的模型把强度去掉")
        XCTAssertEqual(stripped.aspectRatio, "16:9")

        request.aspectRatio = "auto"
        XCTAssertThrowsError(try ImageService.normalize(request, spec: plain), "承接的模型不支持 auto 就明说") { error in
            XCTAssertTrue(error.localizedDescription.contains("沿用首图"))
        }
        // 不带引用图时 auto 只是个不认识的比例，回到默认值
        request.references = []
        XCTAssertEqual(try ImageService.normalize(request, spec: plain).aspectRatio, "1:1")
    }

    func testRecordKeepsCopiesOfReferencesWithTheHistory() throws {
        var request = ImageRequest(prompt: "x")
        request.references = [reference(strength: 0.3), reference(ImageFixtures.jpegData),
                              ImageReference(url: URL(string: "https://img.example/ref.png")!)]
        let item = try service.record(result(), request: request, spec: spec(), account: "a", client: "c")
        let references = try XCTUnwrap(item.references)
        XCTAssertEqual(references.count, 3)
        // 字节形式的存进默认目录：历史回填、再拿它当引用图都靠这份；网址形式的只记下地址
        XCTAssertEqual(references[0].image, "/images/\(item.id)-ref-1.png")
        XCTAssertEqual(references[0].strength, 0.3)
        XCTAssertEqual(references[1].image, "/images/\(item.id)-ref-2.jpg")
        XCTAssertEqual(references[2].image, "https://img.example/ref.png")
        for saved in references.prefix(2) {
            let url = service.imagesDirectory.appendingPathComponent(String(saved.image.dropFirst("/images/".count)))
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), saved.image)
        }
        XCTAssertEqual(try Data(contentsOf: service.imagesDirectory.appendingPathComponent("\(item.id)-ref-2.jpg")), ImageFixtures.jpegData)

        // 历史落盘后另一个实例读得到；删除记录时引用图的副本一起清掉
        let reloaded = ImageService(dataDirectory: directory)
        XCTAssertEqual(reloaded.history().first?.references, references)
        XCTAssertTrue(reloaded.deleteHistory(id: item.id))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: service.imagesDirectory.path), [])
        XCTAssertNil(ImageService(dataDirectory: directory).history().first)

        // 不带引用图的记录没有这个字段：旧历史文件照样读得出来
        let plain = try service.record(result(), request: ImageRequest(prompt: "y"), spec: spec(), account: "a", client: "c")
        XCTAssertNil(plain.references)
    }

    func testPruningHistoryAlsoRemovesReferenceCopies() throws {
        var request = ImageRequest(prompt: "x")
        request.references = [reference()]
        let first = try service.record(result(), request: request, spec: spec(), account: "a", client: "c")
        for _ in 0..<ImageService.historyLimit {
            _ = try service.record(result(), request: request, spec: spec(), account: "a", client: "c")
        }
        XCTAssertEqual(service.history().count, ImageService.historyLimit)
        XCTAssertNil(service.history().first { $0.id == first.id }, "最早的那条被裁掉了")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: service.imagesDirectory.path).count, ImageService.historyLimit * 2,
                       "每条记录留一张生成的图和一张引用图，被裁掉的那条的引用图也删了")
    }

    // MARK: 提示词库

    func testPromptLibraryCombinesBuiltinAndCustom() throws {
        let web = temporaryDirectory()
        try #"{"categories":[{"id":"landscape","name":"风景"}],"negativeCommon":"blurry","items":[{"id":"p1","category":"landscape","title":"日出","prompt":"sunrise"}]}"#
            .write(to: web.appendingPathComponent(ImageService.builtinPromptsPath), atomically: true, encoding: .utf8)
        let service = ImageService(dataDirectory: directory, webRoot: web)
        XCTAssertEqual(service.promptLibrary().items.map(\.id), ["p1"])
        XCTAssertEqual(service.promptLibrary().negativeCommon, "blurry")

        let added = service.addPrompt(title: " 夜景 ", prompt: "city night", negative: "daylight")
        XCTAssertEqual(added.category, "custom")
        XCTAssertEqual(added.title, "夜景")
        XCTAssertEqual(service.promptLibrary().items.map(\.id), ["p1", added.id], "内置的在前，自己加的在后")
        XCTAssertFalse(service.deletePrompt(id: "p1"), "内置的不能删")
        XCTAssertTrue(service.deletePrompt(id: added.id))
        XCTAssertEqual(service.promptLibrary().items.map(\.id), ["p1"])
        XCTAssertEqual(ImageService(dataDirectory: directory, webRoot: web).promptLibrary().items.map(\.id), ["p1"], "删除已落盘")

        let empty = service.addPrompt(title: "", prompt: "x", negative: nil)
        XCTAssertFalse(service.promptLibrary().items.contains { $0.id == empty.id }, "空标题不保存")
        let emptyWeb = ImageService(dataDirectory: directory, webRoot: nil)
        XCTAssertEqual(emptyWeb.promptLibrary().items.count, 0, "没有打包提示词库时是空的")
    }

    // MARK: 提示词检索

    private func prompt(_ id: String, _ category: String, _ title: String, _ prompt: String,
                        tags: [String] = [], source: String? = nil, featured: Bool = false) -> ImagePrompt {
        var item = ImagePrompt(id: id, category: category, title: title, prompt: prompt, tags: tags)
        item.source = source
        item.featured = featured
        return item
    }

    private var searchLibrary: ImagePromptLibrary {
        ImagePromptLibrary(
            categories: [ImagePromptCategory(id: "poster", name: "海报与排版"),
                         ImagePromptCategory(id: "ui", name: "UI 与界面"),
                         ImagePromptCategory(id: "custom", name: "我添加的")],
            negativeCommon: "",
            items: [
                prompt("a", "poster", "咖啡店开业海报", "A minimal coffee shop opening poster with bold typography", tags: ["Poster"]),
                prompt("b", "poster", "音乐节海报", "music festival poster, neon colors", tags: ["Poster", "Creative"], featured: true),
                prompt("c", "ui", "Analytics dashboard", "A clean analytics dashboard UI for a coffee roastery", tags: ["UI"]),
                prompt("d", "ui", "咖啡 App 界面", "mobile app screens for ordering coffee", tags: ["UI"]),
                prompt("e", "custom", "我的咖啡", "latte art, close up", source: "custom"),
            ],
            templates: [
                ImagePromptTemplate(id: "t-poster", title: "海报排版系统", category: "poster", tags: ["Poster", "Typography"],
                                    useWhen: "用于活动海报", guidance: ["先定网格"], pitfalls: ["别塞太多字"]),
                ImagePromptTemplate(id: "t-ui", title: "UI 截图系统", category: "ui", tags: ["UI"]),
            ])
    }

    private func ids(_ query: ImagePromptSearch.Query, favorites: Set<String> = [], file: StaticString = #filePath, line: UInt = #line) -> [String] {
        let library = searchLibrary
        return ImagePromptSearch.search(library.items, library: library, favorites: favorites, query: query).map(\.item.id)
    }

    func testSearchRanksTitleThenTagsThenPromptText() {
        // 中文标题直接命中；同分的保持库里的顺序
        XCTAssertEqual(ids(.init(text: "咖啡")), ["a", "d", "e"])
        // 英文关键词落到提示词正文：越靠前越相关
        XCTAssertEqual(ids(.init(text: "COFFEE")), ["a", "d", "c"], "不分大小写")
        // 标签也算；精选的略往前排
        XCTAssertEqual(ids(.init(text: "poster")), ["b", "a"])
        XCTAssertEqual(ids(.init(text: "海报")), ["b", "a"], "标题里命中，精选的排在前面")
        // 多个词是与的关系，各自命中不同字段也可以
        XCTAssertEqual(ids(.init(text: "咖啡 海报")), ["a"])
        XCTAssertEqual(ids(.init(text: "咖啡 ui")), ["d"])
        XCTAssertTrue(ids(.init(text: "没有这个词")).isEmpty)
        // 分类名「UI 与界面」也命中，标题命中的排在前面
        XCTAssertEqual(ids(.init(text: "界面")), ["d", "c"])
        XCTAssertEqual(ids(.init(text: "界面", limit: 1)), ["d"], "限制条数")
        XCTAssertEqual(ids(.init(text: "界面", limit: 0)), ["d"], "至少一条")
        XCTAssertEqual(ids(.init(text: "咖啡", category: "ui")), ["d"], "关键词与分类一起筛")
    }

    func testSearchSnippetsShowWhereTheMatchIs() {
        var extended = searchLibrary
        extended.items = [ImagePrompt(id: "long", category: "poster", title: "长文",
                                      prompt: String(repeating: "intro padding. ", count: 20) + "the keyword appears here then more text follows")]
        let hit = ImagePromptSearch.search(extended.items, library: extended, query: .init(text: "keyword"))[0]
        XCTAssertTrue(hit.snippet.contains("the keyword appears here"), hit.snippet)
        XCTAssertTrue(hit.snippet.hasPrefix("…"), "命中的不在开头时前面留省略号")
        XCTAssertLessThan(hit.snippet.count, 250, "只带命中位置附近的一段，不是整段正文")
        XCTAssertEqual(ImagePromptSearch.snippet("first line\nsecond line", around: nil), "first line second line", "换行压成空格")
        XCTAssertEqual(ImagePromptSearch.snippet("short", around: nil), "short")
    }

    func testSearchFiltersByCategorySourceAndFavorites() {
        XCTAssertEqual(ids(.init(text: "", category: "ui")), ["c", "d"], "没有关键词时保持库里的顺序")
        XCTAssertEqual(ids(.init(text: "", source: "custom")), ["e"])
        XCTAssertEqual(ids(.init(text: "", source: "builtin")), ["a", "b", "c", "d"], "没写来源的按内置预设算")
        XCTAssertEqual(ids(.init(text: "", favoritesOnly: true), favorites: ["b", "e", "gone"]), ["b", "e"], "收藏里已经不存在的 id 不算数")
        XCTAssertEqual(ids(.init(text: "咖啡", favoritesOnly: true), favorites: ["e"]), ["e"])
    }

    func testSimilarPromptsPreferTheSameCategoryAndSharedWords() {
        let items = searchLibrary.items
        let similar = ImagePromptSearch.similar(items[0], in: items)
        XCTAssertEqual(similar.map(\.id), ["b", "d", "c", "e"], "同分类优先；其次正文与标题的重合；不含自己")
        XCTAssertEqual(ImagePromptSearch.similar(items[0], in: items, limit: 2).map(\.id), ["b", "d"])
        XCTAssertEqual(ImagePromptSearch.similar(items[0], in: [items[0]]), [])
        XCTAssertEqual(ImagePromptSearch.similar(items[4], in: items).map(\.id), ["d", "a"], "「我的咖啡」与两个标题带咖啡的相近，中文词重合多的在前")
    }

    func testTemplatesFollowTheCategory() {
        let templates = ImagePromptSearch.templates(for: searchLibrary.items[0], in: searchLibrary)
        XCTAssertEqual(templates.map(\.id), ["t-poster"])
        XCTAssertEqual(templates[0].guidance, ["先定网格"])
        XCTAssertTrue(ImagePromptSearch.templates(for: searchLibrary.items[4], in: searchLibrary).isEmpty, "自己加的提示词没有对应的指南")
    }

    func testServiceSearchAndDetailCombineLibraryFavoritesAndCustomPrompts() throws {
        let service = ImageService(dataDirectory: directory)
        let added = service.addPrompt(title: "咖啡店菜单", prompt: "menu design for a coffee shop", negative: nil)
        XCTAssertTrue(service.setFavorite(id: added.id, on: true))
        let hits = service.searchPrompts(.init(text: "咖啡", favoritesOnly: true))
        XCTAssertEqual(hits.map(\.item.id), [added.id])
        let detail = try XCTUnwrap(service.promptDetail(id: added.id))
        XCTAssertEqual(detail.item.prompt, "menu design for a coffee shop")
        XCTAssertTrue(detail.similar.isEmpty, "库里没有别的提示词与它相似")
        XCTAssertNil(service.promptDetail(id: "nope"))
        XCTAssertEqual(hits[0].snippet, "menu design for a coffee shop")
    }

    func testFavoritesPersistAndOnlyCoverExistingPrompts() throws {
        let web = temporaryDirectory()
        try #"{"categories":[{"id":"landscape","name":"风景"}],"negativeCommon":"","items":[{"id":"p1","category":"landscape","title":"日出","prompt":"sunrise"}]}"#
            .write(to: web.appendingPathComponent(ImageService.builtinPromptsPath), atomically: true, encoding: .utf8)
        let service = ImageService(dataDirectory: directory, webRoot: web)
        XCTAssertFalse(service.setFavorite(id: "nope", on: true), "只能收藏库里有的")
        XCTAssertTrue(service.setFavorite(id: "p1", on: true))
        let added = service.addPrompt(title: "夜景", prompt: "city night", negative: nil)
        XCTAssertEqual(added.source, "custom")
        XCTAssertTrue(service.setFavorite(id: added.id, on: true))
        XCTAssertEqual(service.favorites(), [added.id, "p1"])
        XCTAssertEqual(ImageService(dataDirectory: directory, webRoot: web).favorites(), [added.id, "p1"], "收藏已落盘")
        XCTAssertTrue(service.setFavorite(id: "p1", on: false))
        XCTAssertEqual(service.favorites(), [added.id])
        XCTAssertTrue(service.deletePrompt(id: added.id))
        XCTAssertTrue(service.favorites().isEmpty, "删掉自己加的提示词，收藏也跟着去掉")
        let tagged = service.addPrompt(title: "带标签", prompt: "p", negative: nil, tags: [" 海报 ", "x", "  "])
        XCTAssertEqual(tagged.tags, ["海报", "x"])
    }

    /// 随应用打包的提示词库是脚本生成的（scripts/build-prompt-library）：这里守住它的形状，
    /// 改坏了导入脚本、缩略图没跟着生成，都会在这里暴露
    func testBundledPromptLibraryIsWellFormed() throws {
        let web = URL(fileURLWithPath: #filePath)          // macos/Tests/CodingBalanceTests/
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/web", isDirectory: true)
        let url = web.appendingPathComponent(ImageService.builtinPromptsPath)
        guard FileManager.default.fileExists(atPath: url.path) else { throw XCTSkip("没有打包的提示词库") }
        let library = try JSONDecoder().decode(ImagePromptLibrary.self, from: Data(contentsOf: url))

        XCTAssertGreaterThanOrEqual(library.items.count, 500, "awesome-gpt-image-2 的案例都导入了吗")
        let ids = library.items.map(\.id)
        XCTAssertEqual(ids.count, Set(ids).count, "id 必须唯一：收藏、历史回填与 MCP 都靠它引用")
        let categoryIDs = Set(library.categories.map(\.id))
        XCTAssertTrue(library.items.allSatisfy { categoryIDs.contains($0.category) })
        XCTAssertFalse(library.items.contains { $0.id.hasPrefix("c_") }, "c_ 留给用户自己添加的提示词")
        XCTAssertTrue(library.items.allSatisfy { !$0.title.isEmpty && !$0.prompt.isEmpty })

        // 案例带缩略图与出处；缩略图真的在包里
        let cases = library.items.filter { $0.source == "awesome" }
        XCTAssertGreaterThan(cases.count, 500)
        XCTAssertTrue(cases.allSatisfy { $0.image?.hasPrefix("/thumbs/") == true && $0.credit != nil }, "案例都带缩略图与作者署名")
        XCTAssertTrue(cases.contains { $0.sourceURL == nil }, "少数案例没有原帖链接，界面不能假设一定有")
        let missing = cases.filter { !FileManager.default.fileExists(atPath: web.appendingPathComponent(String($0.image!.dropFirst())).path) }
        XCTAssertEqual(missing.map(\.id), [], "这些案例缺缩略图")
        XCTAssertFalse(library.negativeCommon.isEmpty, "通用负面词给不支持负面提示词输入的模型兜底")

        // 写法指南指向真实存在的分类与案例；来源与许可信息完整
        XCTAssertGreaterThanOrEqual(library.templates.count, 20)
        let byID = Dictionary(uniqueKeysWithValues: library.items.map { ($0.id, $0) })
        for template in library.templates {
            XCTAssertTrue(categoryIDs.contains(template.category ?? ""), template.id)
            XCTAssertFalse(template.useWhen?.isEmpty ?? true, "\(template.id) 缺适用场景")
            XCTAssertFalse(template.guidance.isEmpty, "\(template.id) 缺要点")
            XCTAssertTrue(template.exampleCases.allSatisfy { byID[$0] != nil }, "\(template.id) 的范例案例不存在")
        }
        let awesome = try XCTUnwrap(library.sources.first { $0.id == "awesome" })
        XCTAssertEqual(awesome.license, "MIT")
        XCTAssertEqual(awesome.url, "https://github.com/freestylefly/awesome-gpt-image-2")
        XCTAssertEqual(library.digest?.count, 12)

        // 真实数据上的检索与相似
        let started = Date()
        let posters = ImagePromptSearch.search(library.items, library: library, query: .init(text: "海报", limit: 50))
        XCTAssertEqual(posters.count, 50, "海报类案例很多，应该能取满")
        XCTAssertTrue(posters[0].score >= posters[posters.count - 1].score)
        let infographics = ImagePromptSearch.search(library.items, library: library, query: .init(text: "infographic", category: "cat-infographic"))
        XCTAssertFalse(infographics.isEmpty)
        XCTAssertTrue(infographics.allSatisfy { $0.item.category == "cat-infographic" })
        for item in [library.items[0], library.items[200], library.items[400]] {
            let similar = ImagePromptSearch.similar(item, in: library.items)
            XCTAssertEqual(similar.count, ImagePromptSearch.similarLimit)
            XCTAssertFalse(similar.contains { $0.id == item.id })
            XCTAssertTrue(similar.contains { $0.category == item.category }, "\(item.id) 的相似提示词里应该有同分类的")
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 2, "五百多条上的检索与相似不能慢")
    }

    /// 工作台专用 Key 只注入工作台文档。脚本、样式、文档里只要出现占位符，就等于把 Key 交了出去；
    /// 文档引用的脚本与样式也都得真的在（打包后改名漏改会让工作台打不开）
    func testWorkbenchKeepsTheKeyPlaceholderInTheDocumentOnly() throws {
        let web = URL(fileURLWithPath: #filePath)          // macos/Tests/CodingBalanceTests/
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/web", isDirectory: true)
        let document = web.appendingPathComponent("index.html")
        guard FileManager.default.fileExists(atPath: document.path) else { throw XCTSkip("没有打包的工作台") }

        var texts: [String: String] = [:]
        let files = try XCTUnwrap(FileManager.default.enumerator(at: web, includingPropertiesForKeys: nil))
        for case let url as URL in files where ["html", "js", "css", "json"].contains(url.pathExtension) {
            texts[url.standardizedFileURL.path] = try String(contentsOf: url, encoding: .utf8)
        }
        XCTAssertGreaterThanOrEqual(texts.count, 5, "工作台的脚本、样式、文档、文档页与提示词库")
        for (path, text) in texts where path != document.standardizedFileURL.path {
            XCTAssertFalse(text.contains("__CB_CLIENT_KEY__"), "\(path)：Key 占位符只能出现在工作台文档里")
        }
        let html = try XCTUnwrap(texts[document.standardizedFileURL.path])
        XCTAssertEqual(html.components(separatedBy: "__CB_CLIENT_KEY__").count, 2, "占位符在工作台文档里恰好出现一次")
        XCTAssertTrue(html.contains("<meta name=\"coding-balance-key\" content=\"__CB_CLIENT_KEY__\""), "占位符只在一个 meta 标签的属性里，不在内联脚本里")
        XCTAssertTrue(html.contains("id=\"root\""), "React 挂载点在")

        // 文档引用的脚本与样式（/assets/ 下、文件名带内容摘要）都在，而且归生图入口管
        let reference = try NSRegularExpression(pattern: #"(?:src|href)=["'](/assets/[^"']+)["']"#)
        var referenced: [String] = []
        for match in reference.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
            referenced.append(String(html[Range(match.range(at: 1), in: html)!]))
        }
        XCTAssertTrue(referenced.contains { $0.hasSuffix(".js") }, "文档引用了打包后的脚本：\(referenced)")
        XCTAssertTrue(referenced.contains { $0.hasSuffix(".css") }, "文档引用了打包后的样式：\(referenced)")
        for path in referenced {
            XCTAssertTrue(FileManager.default.fileExists(atPath: web.appendingPathComponent(String(path.dropFirst())).path), "\(path) 不存在")
            XCTAssertTrue(ImageRoutes.isOwnedPath(path), "\(path) 由生图入口提供")
        }
        // 打包后的脚本是完整的一捆，不再按相对路径引别的模块；旧版的脚本路径不再提供
        XCTAssertGreaterThanOrEqual(texts.filter { $0.key.hasSuffix(".js") }.count, 1)
        XCTAssertFalse(ImageRoutes.isOwnedPath("/app.js"))
        XCTAssertFalse(ImageRoutes.isOwnedPath("/js/app.js"))
        XCTAssertTrue(ImageRoutes.isOwnedPath("/assets/x.js") && ImageRoutes.isOwnedPath("/library/thumbs/x.jpg"))
    }

    // MARK: 应用里更新的提示词库

    func testImportedLibraryIsUsedOnlyWhenNewerAndCustomPromptsStay() throws {
        let web = temporaryDirectory()
        try #"{"categories":[{"id":"landscape","name":"风景"}],"negativeCommon":"","importedAt":"2026-03-01T00:00:00Z","items":[{"id":"p1","category":"landscape","title":"日出","prompt":"sunrise"}]}"#
            .write(to: web.appendingPathComponent(ImageService.builtinPromptsPath), atomically: true, encoding: .utf8)
        let service = ImageService(dataDirectory: directory, webRoot: web)
        XCTAssertEqual(service.promptLibrary().items.map(\.id), ["p1"], "没有导入过：用打包的")
        XCTAssertEqual(service.promptUpdateStatus().running, false)

        var imported = ImagePromptLibrary(categories: [ImagePromptCategory(id: "c9", name: "新的一类")], negativeCommon: "new", items: [ImagePrompt(id: "p9", category: "c9", title: "新的", prompt: "p")])
        imported.items[0].source = "nano"
        imported.importedAt = "2026-06-01T00:00:00Z"
        let store = ImagePromptLibraryStore(directory: service.promptLibraryDirectory)
        try store.save(imported)
        let reloaded = ImageService(dataDirectory: directory, webRoot: web)
        XCTAssertEqual(reloaded.promptLibrary().items.map(\.id), ["p9"], "导入的比打包的新：用它")
        XCTAssertEqual(reloaded.promptLibrary().negativeCommon, "new")
        XCTAssertTrue(reloaded.setFavorite(id: "p9", on: true), "新导入的能收藏")
        XCTAssertFalse(reloaded.setFavorite(id: "p1", on: true), "打包的那条已经不在生效的库里")
        let added = reloaded.addPrompt(title: "夜景", prompt: "city night", negative: nil)
        XCTAssertTrue(reloaded.setFavorite(id: added.id, on: true))
        XCTAssertEqual(reloaded.promptLibrary().items.map(\.id), ["p9", added.id], "自己添加的照旧叠在后面")

        // 应用升级后打包的更新：打包的重新生效
        imported.importedAt = "2026-01-01T00:00:00Z"
        try store.save(imported)
        let upgraded = ImageService(dataDirectory: directory, webRoot: web)
        XCTAssertEqual(upgraded.promptLibrary().items.map(\.id), ["p1", added.id])
        XCTAssertEqual(upgraded.favorites(), [added.id, "p9"], "收藏的记录不动，等那一条回来还在")
    }
}
