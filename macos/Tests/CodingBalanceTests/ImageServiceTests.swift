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
        XCTAssertTrue(item.images.isEmpty, "另存的文件没有站内路径")
        XCTAssertTrue(service.deleteHistory(id: item.id))
        XCTAssertTrue(FileManager.default.fileExists(atPath: item.files[0]), "另存的文件不随记录删除")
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
}
