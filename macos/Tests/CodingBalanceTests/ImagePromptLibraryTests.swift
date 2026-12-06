import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import CodingBalance

/// 应用里更新提示词库：各来源的解析结果怎么合成库、缩略图怎么做、更新任务怎么跑、原图怎么取。
/// 取文件都换成按地址回内容的假站点，不联网
final class ImagePromptLibraryTests: XCTestCase {
    private var directory: URL!
    private let awesome = PromptSourceDefinition.all[0]

    override func setUpWithError() throws {
        directory = temporaryDirectory()
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    // MARK: 辅助

    /// awesome-gpt-image-2 的两个文件缩出来的
    private static let cases = """
    {"cases":[
      {"id":1,"title":"咖啡店开业海报","image":"/images/case1.jpg","category":"Poster","styles":["Poster"],"scenes":["coffee"],"prompt":"A minimal coffee shop opening poster with bold typography.","sourceLabel":"@someone","sourceUrl":"https://x.com/someone/status/1","featured":true},
      {"id":2,"title":"音乐节海报","image":"/images/case2.jpg","category":"Poster","styles":["Poster"],"scenes":["music"],"prompt":"music festival poster, neon colors","sourceLabel":"@someone"},
      {"id":3,"title":"雪山日出","image":"/images/case3.png","category":"Landscape","styles":["Landscape"],"scenes":["mountain"],"prompt":"snow mountain sunrise"}]}
    """
    private static let style = """
    {"categories":[{"id":"cat-poster","value":"Poster","title":{"zh":"海报与排版","en":"Poster"}},
                   {"id":"cat-landscape","value":"Landscape","title":{"zh":"风景","en":"Landscape"}}],
     "templates":[{"id":"poster-layout-system","title":{"zh":"海报排版系统","en":"Poster layout"},"category":"Poster","tags":["Poster"],
                   "guidance":{"zh":["先定网格"],"en":["Set the grid first"]},"exampleCases":[1,2]}]}
    """

    /// 随应用打包的库：一条案例（缩略图在 /thumbs/ 下）与一条预设
    private func bundled(importedAt: String? = nil) -> ImagePromptLibrary {
        var library = ImagePromptLibrary()
        library.categories = [ImagePromptCategory(id: "cat-poster", name: "海报与排版", source: "awesome"),
                              ImagePromptCategory(id: "landscape", name: "风景自然")]
        library.negativeCommon = "blurry"
        library.sources = [ImagePromptSource(id: "builtin", name: "精选预设", license: "", author: "Coding Balance"),
                           ImagePromptSource(id: "awesome", name: "awesome-gpt-image-2")]
        var case1 = ImagePrompt(id: "case1", category: "cat-poster", title: "咖啡店开业海报", prompt: "A minimal coffee shop opening poster with bold typography.")
        case1.source = "awesome"
        case1.image = "/thumbs/case1.jpg"
        case1.featured = true
        library.items = [case1, ImagePrompt(id: "l1", category: "landscape", title: "雪山湖泊日出", prompt: "majestic snow-capped mountain range")]
        library.digest = "bundled-digest"
        library.importedAt = importedAt
        return library
    }

    /// 上一次导入的库：时间比打包的新，里面有 songtianlun/awesome-prompts 的一条
    private func previous() -> ImagePromptLibrary {
        var library = ImagePromptLibrary()
        library.categories = [ImagePromptCategory(id: "stl-brand", name: "品牌", source: "stl"),
                              ImagePromptCategory(id: "cat-poster", name: "海报与排版", source: "awesome")]
        library.items = [ImagePrompt(id: "case1", category: "cat-poster", title: "咖啡店开业海报", prompt: "A minimal coffee shop opening poster with bold typography."),
                         ImagePrompt(id: "stl-9", category: "stl-brand", title: "Logo 设计", prompt: "minimal logo design for a coffee brand")]
        library.items[0].source = "awesome"
        library.items[0].image = "/thumbs/case1.jpg"
        library.items[0].original = awesome.raw + "/data/images/case1.jpg"
        library.items[1].source = "stl"
        library.items[1].image = "/library/thumbs/stl-9.jpg"
        library.items[1].original = "https://example.test/stl/9.webp"
        library.importedAt = "2026-01-01T00:00:00Z"
        return library
    }

    /// 按地址回内容的假站点，记下取过什么
    private final class FakeWeb: @unchecked Sendable {
        private let lock = NSLock()
        private let files: [String: Data]
        private var counts: [String: Int] = [:]

        init(_ files: [String: Data]) { self.files = files }

        func fetch(_ url: URL) async throws -> Data {
            record(url.absoluteString)
            guard let data = files[url.absoluteString] else { throw ImagePromptUpdater.Failure.http(404) }
            return data
        }

        /// 某个地址被取了几次
        func hits(_ url: String) -> Int {
            lock.lock()
            defer { lock.unlock() }
            return counts[url] ?? 0
        }

        private func record(_ url: String) {
            lock.lock()
            counts[url, default: 0] += 1
            lock.unlock()
        }
    }

    /// 一张纯色的图：PNG，可以带透明
    private static func image(width: Int, height: Int, alpha: Bool = false) -> Data {
        let info = alpha ? CGImageAlphaInfo.premultipliedLast.rawValue : CGImageAlphaInfo.noneSkipLast.rawValue
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info)!
        context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.9, alpha: alpha ? 0.5 : 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let output = NSMutableData()
        let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return output as Data
    }

    /// 一张图左下角像素的 RGB
    private static func cornerPixel(of data: Data) -> (red: Int, green: Int, blue: Int) {
        let source = CGImageSourceCreateWithData(data as CFData, nil)!
        let image = CGImageSourceCreateImageAtIndex(source, 0, nil)!
        var pixels = [UInt8](repeating: 0, count: 4)
        let context = CGContext(data: &pixels, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return (Int(pixels[0]), Int(pixels[1]), Int(pixels[2]))
    }

    /// 等更新任务跑完
    private func settled(_ updater: ImagePromptUpdater, file: StaticString = #filePath, line: UInt = #line) async -> ImagePromptUpdater.Status {
        for _ in 0..<1_000 {
            let status = updater.status()
            if !status.running { return status }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("更新任务没有结束", file: file, line: line)
        return updater.status()
    }

    // MARK: 合成

    func testPlanComposesSourcesDedupesAndKeepsFailedOnes() throws {
        let definitions = PromptSourceDefinition.all
        let imported = try ImagePromptLibraryBuilder.parse(awesome, files: [Data(Self.cases.utf8), Data(Self.style.utf8)])
        var duplicate = ImportedPromptSource()
        duplicate.cases.append(ImportedPromptCase(id: "nb-1", title: "和案例 1 是同一条", prompt: "a minimal coffee shop opening poster, with bold typography!",
                                                  images: ["https://example.test/nb1.jpg"]))
        let results: [(definition: PromptSourceDefinition, result: Result<ImportedPromptSource, Error>)] = [
            (definitions[0], .success(imported)),
            (definitions[1], .failure(ImagePromptUpdater.Failure.http(404))),
            (definitions[2], .success(ImportedPromptSource())),
            (definitions[3], .success(duplicate)),
            (definitions[4], .success(ImportedPromptSource())),
            (definitions[5], .success(ImportedPromptSource())),
            (definitions[6], .success(ImportedPromptSource())),
        ]
        let thumbs = directory.appendingPathComponent("thumbs", isDirectory: true)
        try FileManager.default.createDirectory(at: thumbs, withIntermediateDirectories: true)

        let plan = ImagePromptLibraryBuilder.plan(previous: previous(), bundled: bundled(), thumbsDirectory: thumbs, results: results)
        let library = plan.library
        XCTAssertEqual(library.items.map(\.id), ["case1", "case2", "case3", "stl-9", "l1"], "各来源的在前，预设排在最后；没取到的来源沿用上一次的条目")
        XCTAssertEqual(library.sources.map(\.id), ["builtin", "awesome", "stl", "gpt4o", "nano", "seedream", "nbpro", "evolink"])
        XCTAssertEqual(library.sources[1].license, "MIT")
        XCTAssertEqual(library.categories.map(\.id), ["cat-poster", "cat-landscape", "stl-brand", "landscape"])
        XCTAssertEqual(library.categories.last?.source, nil, "预设的分类跟着打包的那份走")
        XCTAssertEqual(library.negativeCommon, "blurry")
        XCTAssertEqual(library.templates.map(\.id), ["poster-layout-system"])

        let reports = plan.reports
        XCTAssertEqual(reports.map(\.id), ["awesome", "stl", "gpt4o", "nano", "seedream", "nbpro", "evolink"])
        XCTAssertEqual(reports[0].count, 3)
        XCTAssertEqual(reports[0].added, 2, "案例 2、3 是新来的")
        XCTAssertEqual(reports[0].updated, 1, "案例 1 上一次就有")
        XCTAssertTrue(reports[1].failed)
        XCTAssertEqual(reports[1].count, 1, "没取到的来源记着沿用的条数")
        XCTAssertTrue(reports[1].note?.contains("404") == true)
        XCTAssertEqual(reports[3].duplicates, 1, "和案例 1 只差大小写与标点的提示词不再收一遍")
        XCTAssertEqual(reports[3].count, 0)

        let case1 = library.items[0]
        let case2 = library.items[1]
        XCTAssertEqual(case1.image, "/thumbs/case1.jpg", "随应用打包的缩略图一直能用，不重新下载")
        XCTAssertEqual(case1.original, awesome.raw + "/data/images/case1.jpg", "案例记下原图的地址")
        XCTAssertEqual(case1.credit, "@someone")
        XCTAssertEqual(case1.sourceURL, "https://x.com/someone/status/1")
        XCTAssertTrue(case1.featured, "精选的标记留着")
        XCTAssertTrue(case1.tags.contains("coffee"), "标签 = 风格 + 场景")
        XCTAssertEqual(case2.category, "cat-poster")
        XCTAssertEqual(case2.image, "/library/thumbs/case2.jpg")
        XCTAssertEqual(plan.downloads.map(\.id), ["case2", "case3"], "还没有缩略图的排进下载清单")
        XCTAssertEqual(plan.downloads.first?.url, awesome.raw + "/data/images/case2.jpg")
        XCTAssertEqual(library.items[3].image, "/library/thumbs/stl-9.jpg", "沿用上一次的条目连图一起留着")
        XCTAssertNil(library.items[4].image)

        // 缩略图下载完：没下载到的那条去掉预览图，算上导入时间与摘要
        try Self.image(width: 400, height: 300).write(to: thumbs.appendingPathComponent("case2.jpg"))
        let finished = ImagePromptLibraryBuilder.finish(plan, thumbsDirectory: thumbs)
        XCTAssertEqual(finished.library.items[1].image, "/library/thumbs/case2.jpg")
        XCTAssertNil(finished.library.items[2].image, "缩略图没下载到的不留破图")
        XCTAssertFalse(finished.library.importedAt?.isEmpty ?? true)
        XCTAssertEqual(finished.library.digest, finished.library.computedDigest())
        XCTAssertEqual(finished.added, 2)
        XCTAssertEqual(finished.updated, 1)
    }

    func testFailedAwesomeKeepsItsTemplatesAndCategories() {
        let definitions = PromptSourceDefinition.all
        var previous = previous()
        previous.templates = [ImagePromptTemplate(id: "poster-layout-system", title: "海报排版系统", category: "cat-poster"),
                              ImagePromptTemplate(id: "stl-guide", title: "品牌指南", category: "stl-brand"),
                              ImagePromptTemplate(id: "not-kept", title: "这一类的案例已经不在了", category: "cat-landscape")]
        let results = definitions.map { definition -> (definition: PromptSourceDefinition, result: Result<ImportedPromptSource, Error>) in
            (definition, .failure(ImagePromptUpdater.Failure.empty))
        }
        let plan = ImagePromptLibraryBuilder.plan(previous: previous, bundled: bundled(), thumbsDirectory: directory, results: results)
        XCTAssertTrue(plan.reports.allSatisfy(\.failed))
        XCTAssertEqual(plan.library.items.map(\.id), ["case1", "stl-9", "l1"], "全部没取到：整份沿用上一次的")
        XCTAssertEqual(plan.library.templates.map(\.id), ["poster-layout-system", "stl-guide"], "这几类的写法指南跟着留下；这一类已经没有案例的没有")
        XCTAssertEqual(plan.library.categories.map(\.id), ["cat-poster", "stl-brand", "landscape"])
        XCTAssertTrue(plan.downloads.isEmpty)
    }

    func testCategoriesAreGuessedForSourcesWithoutOnes() {
        func guess(_ title: String, _ prompt: String) -> String {
            ImagePromptLibraryBuilder.guessCategory(ImportedPromptCase(id: "x", title: title, prompt: prompt))
        }
        XCTAssertEqual(guess("SaaS Dashboard UI", "clean web app dashboard interface screenshot"), "cat-ui")
        XCTAssertEqual(guess("咖啡品牌 Logo", "minimal coffee brand logo design"), "cat-brand")
        XCTAssertEqual(guess("复古人像写真", "vintage film portrait photograph of a woman"), "cat-photo")
        XCTAssertEqual(guess("不知道画什么", ""), "cat-other")
        let item = ImportedPromptCase(id: "x", title: "t", prompt: "p")
        XCTAssertEqual(ImagePromptLibraryBuilder.guessCategory(item), "cat-other")
        // 来源给了分类就不猜
        XCTAssertEqual(item.category, nil)
    }

    func testNewerPicksTheImportedLibraryOnlyWhenItIsNewer() {
        var imported = ImagePromptLibrary(items: [ImagePrompt(id: "p9", category: "c", title: "t", prompt: "p")])
        let bundled = self.bundled(importedAt: "2026-03-01")
        imported.importedAt = nil
        XCTAssertEqual(ImagePromptLibraryBuilder.newer(nil, bundled).items.map(\.id), ["case1", "l1"])
        XCTAssertEqual(ImagePromptLibraryBuilder.newer(imported, bundled).items.map(\.id), ["case1", "l1"], "导入的没记时间：用打包的")
        imported.importedAt = "2026-01-01T00:00:00Z"
        XCTAssertEqual(ImagePromptLibraryBuilder.newer(imported, bundled).items.map(\.id), ["case1", "l1"], "导入的比打包的旧（应用升级了）：用打包的")
        imported.importedAt = "2026-03-02T00:00:00Z"
        XCTAssertEqual(ImagePromptLibraryBuilder.newer(imported, bundled).items.map(\.id), ["p9"])
    }

    func testBilingualPromptsAreComposedAsTwoSectionsAndDedupeIgnoresCase() {
        let both = ImportedPromptCase(id: "x", title: "t", prompt: " 一张海报 ", promptEn: "A poster")
        let composed = ImagePromptLibraryBuilder.composePrompt(both)
        XCTAssertEqual(composed, "[中文]\n一张海报\n\n[English]\nA poster")
        XCTAssertEqual(ImagePromptLibraryBuilder.composePrompt(ImportedPromptCase(id: "x", title: "t", prompt: "只有中文", promptEn: "短")),
                       "只有中文", "英文太短（多半是没翻译）就不写成两段")
        XCTAssertEqual(ImagePromptLibraryBuilder.dedupeKey("A minimal, Coffee-shop poster!"), ImagePromptLibraryBuilder.dedupeKey("a minimal coffee shop poster"))
        XCTAssertNotEqual(ImagePromptLibraryBuilder.dedupeKey("poster"), ImagePromptLibraryBuilder.dedupeKey("portrait"))
    }

    // MARK: 缩略图

    func testThumbnailsAreResizedFlattenedAndRejectedWhenNotImages() throws {
        let thumb = try XCTUnwrap(ImagePromptThumbnails.make(from: Self.image(width: 1024, height: 768, alpha: true)))
        XCTAssertEqual(ImagePromptThumbnails.fileExtension(of: thumb), "jpg")
        let size = try XCTUnwrap(ImagePromptThumbnails.size(of: thumb))
        XCTAssertEqual(size.width, ImagePromptThumbnails.edge)
        XCTAssertEqual(size.height, 288, "长边缩到 384，比例不变")
        // 透明的部分垫上白色：JPEG 没有透明通道，左下角是浅色而不是黑
        let decoded = try XCTUnwrap(CGImageSourceCreateWithData(thumb as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(decoded, 0, nil))
        XCTAssertEqual(image.width, 384)
        XCTAssertTrue([CGImageAlphaInfo.none, .noneSkipLast].contains(image.alphaInfo))
        let corner = Self.cornerPixel(of: thumb)
        XCTAssertGreaterThan(corner.red, 120, "透明的地方垫上白色（红通道 \(corner.red)），不是黑")
        XCTAssertGreaterThan(corner.blue, corner.red, "原来的蓝色还在")

        // 小图不放大
        let small = try XCTUnwrap(ImagePromptThumbnails.make(from: Self.image(width: 64, height: 32)))
        XCTAssertEqual(ImagePromptThumbnails.size(of: small)?.width, 64)

        XCTAssertEqual(ImagePromptThumbnails.fileExtension(of: ImageFixtures.jpegData), "jpg")
        XCTAssertEqual(ImagePromptThumbnails.fileExtension(of: Self.image(width: 8, height: 8)), "png")
        let junk = Data("<html>not an image</html>".utf8)
        XCTAssertNil(ImagePromptThumbnails.make(from: junk))
        XCTAssertNil(ImagePromptThumbnails.size(of: junk))
        XCTAssertNil(ImagePromptThumbnails.fileExtension(of: junk))
    }

    // MARK: 更新任务

    func testUpdaterImportsDownloadsThumbnailsAndSaves() async throws {
        let web = FakeWeb([
            awesome.raw + "/data/cases.json": Data(Self.cases.utf8),
            awesome.raw + "/data/style-library.json": Data(Self.style.utf8),
            awesome.raw + "/data/images/case2.jpg": Self.image(width: 900, height: 600),
            awesome.raw + "/data/images/case3.png": Data("<html>坏图</html>".utf8),
        ])
        let saved = FinishedLibraries()
        let updater = ImagePromptUpdater(fetcher: { try await web.fetch($0) })
        updater.onFinished = { saved.append($0) }

        let first = updater.start(bundled: bundled(), previous: nil, directory: directory)
        XCTAssertTrue(first.running)
        XCTAssertEqual(first.sources.map(\.id), PromptSourceDefinition.all.map(\.id))
        let status = await settled(updater)
        XCTAssertFalse(status.running)
        XCTAssertEqual(status.percent, 100)
        XCTAssertNil(status.error)
        XCTAssertTrue(status.step.contains("6 个来源没取到") == true)
        XCTAssertEqual(status.result?.total, 4, "三条案例加一条预设")
        XCTAssertEqual(status.result?.added, 2)
        XCTAssertEqual(status.result?.updated, 1)
        XCTAssertEqual(status.result?.failedSources.count, 6)
        XCTAssertEqual(status.sources.first?.status, "done")
        XCTAssertEqual(status.sources.first?.count, 3)
        XCTAssertEqual(status.sources.dropFirst().filter { $0.status == "failed" }.count, 6)
        XCTAssertFalse(status.finishedAt?.isEmpty ?? true)

        let store = ImagePromptLibraryStore(directory: directory)
        let library = try XCTUnwrap(store.load(), "新库落盘了")
        XCTAssertEqual(library.items.map(\.id), ["case1", "case2", "case3", "l1"])
        XCTAssertEqual(library.items[0].image, "/thumbs/case1.jpg")
        XCTAssertEqual(library.items[1].image, "/library/thumbs/case2.jpg")
        XCTAssertNil(library.items[2].image, "缩略图没下载到的不留破图")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: store.thumbs.path).sorted(), ["case2.jpg"])
        XCTAssertFalse(library.importedAt?.isEmpty ?? true)
        XCTAssertEqual(library.digest, library.computedDigest())
        XCTAssertEqual(saved.items.map { $0.items.map(\.id) }, [["case1", "case2", "case3", "l1"]])
        XCTAssertEqual(web.hits("case1.jpg"), 0, "随应用打包的缩略图不重新下载")
        XCTAssertEqual(web.hits(awesome.raw + "/data/images/case2.jpg"), 1)

        // 再更新一次：已经有缩略图的不再下载，条目都算「更新」
        let second = ImagePromptUpdater(fetcher: { try await web.fetch($0) })
        second.start(bundled: bundled(), previous: library, directory: directory)
        let again = await settled(second)
        XCTAssertEqual(again.result?.total, 4)
        XCTAssertEqual(again.result?.added, 0)
        XCTAssertEqual(again.result?.updated, 3)
        XCTAssertEqual(web.hits(awesome.raw + "/data/images/case2.jpg"), 1, "已经有了就不取")
        XCTAssertEqual(store.load()?.items.map(\.id), ["case1", "case2", "case3", "l1"])
    }

    func testSecondUpdateKeepsTheItemsOfASourceThatFails() async throws {
        let web = FakeWeb([
            awesome.raw + "/data/cases.json": Data(Self.cases.utf8),
            awesome.raw + "/data/style-library.json": Data(Self.style.utf8),
            awesome.raw + "/data/images/case2.jpg": Self.image(width: 900, height: 600),
            awesome.raw + "/data/images/case3.png": Self.image(width: 900, height: 600),
        ])
        let earlier = previous()
        let thumbs = ImagePromptLibraryStore(directory: directory).thumbs
        try FileManager.default.createDirectory(at: thumbs, withIntermediateDirectories: true)
        try ImageFixtures.jpegData.write(to: thumbs.appendingPathComponent("stl-9.jpg"))

        let updater = ImagePromptUpdater(fetcher: { try await web.fetch($0) })
        updater.start(bundled: bundled(), previous: earlier, directory: directory)
        let status = await settled(updater)
        XCTAssertEqual(status.result?.total, 5, "三条案例、沿用的一条、一条预设")
        XCTAssertEqual(status.sources[1].status, "failed")
        XCTAssertEqual(status.sources[1].count, 1)
        let library = try XCTUnwrap(ImagePromptLibraryStore(directory: directory).load())
        XCTAssertEqual(library.items.map(\.id), ["case1", "case2", "case3", "stl-9", "l1"])
        XCTAssertEqual(library.items[3].image, "/library/thumbs/stl-9.jpg")
        XCTAssertEqual(library.categories.map(\.id), ["cat-poster", "cat-landscape", "stl-brand", "landscape"])
        XCTAssertEqual(web.hits("stl/9.webp"), 0, "上一次已经有的缩略图不动")
    }

    func testOversizedOrEmptyFilesAreRejectedWithoutStoppingTheOthers() async throws {
        let web = FakeWeb([
            awesome.raw + "/data/cases.json": Data(Self.cases.utf8),
            awesome.raw + "/data/style-library.json": Data(),
        ])
        let updater = ImagePromptUpdater(fetcher: { try await web.fetch($0) })
        updater.start(bundled: bundled(), previous: nil, directory: directory)
        let status = await settled(updater)
        XCTAssertEqual(status.sources.first?.status, "failed", "必需的文件是空的：这个来源失败")
        XCTAssertFalse(status.sources.first?.note?.isEmpty ?? true, "写明是哪个文件的问题")
        XCTAssertEqual(status.result?.total, 2, "这一家没取到：沿用随应用打包的那条案例，加一条预设")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: ImagePromptLibraryStore(directory: directory).thumbs.path), [])
        XCTAssertNil(updater.status().error, "一个来源失败不算整个更新失败")
    }

    /// 没下载到的缩略图要写进应用日志：是哪几张、为什么。界面上只说了张数，回头排查得靠这一行。
    /// 还要分清两种：来源那边的图已经没了的（换网络也没用），和这一轮没取到的（下次更新时补上）
    func testMissingThumbnailsAreLoggedAndSortedIntoOnesToRetryAndOnesGone() async throws {
        let web = FakeWeb([
            awesome.raw + "/data/cases.json": Data(Self.cases.utf8),
            awesome.raw + "/data/style-library.json": Data(Self.style.utf8),
            // 案例 3 的地址有文件，但不是图片
            awesome.raw + "/data/images/case3.png": Data("not an image".utf8),
        ])
        let lines = Lines()
        let updater = ImagePromptUpdater(fetcher: { url in
            // 案例 2 的图两次都连不上
            if url.lastPathComponent == "case2.jpg" { throw URLError(.timedOut) }
            return try await web.fetch(url)
        }, log: { lines.append($0) })
        updater.start(bundled: bundled(), previous: nil, directory: directory)
        let status = await settled(updater)
        let result = try XCTUnwrap(status.result)
        XCTAssertEqual(result.missingThumbs, 1, "连不上的那张下次再试")
        XCTAssertEqual(result.unavailableThumbs, 1, "取回来的不是图片：来源那边的问题")
        // 只准备了 awesome 一家的文件，其余六家没取到，step 开头还多一段；这里只看讲缩略图的后半句
        XCTAssertEqual(status.step.components(separatedBy: "没取到").last, "，1 张缩略图没下载到（下次更新时补上），1 张预览图在来源处已经打不开")
        XCTAssertEqual(lines.all.count, 1, "一次更新写一行，两种都在里面")
        let line = try XCTUnwrap(lines.all.first)
        XCTAssertTrue(line.contains("2 张缩略图没下载到"), line)
        XCTAssertTrue(line.contains("case2（"), line)
        XCTAssertTrue(line.contains("case3（取回来的不是能用的图片"), line)
    }

    /// 地址还在、图已经没了的（404、403）也算来源处打不开，不算这一轮没下载到
    func testImagesDeletedAtTheSourceAreNotReportedAsDownloadsToRetry() async throws {
        let web = FakeWeb([
            awesome.raw + "/data/cases.json": Data(Self.cases.utf8),
            awesome.raw + "/data/style-library.json": Data(Self.style.utf8),
            awesome.raw + "/data/images/case3.png": Self.image(width: 900, height: 600),
        ])
        let updater = ImagePromptUpdater(fetcher: { url in
            if url.lastPathComponent == "case2.jpg" { throw ImagePromptUpdater.Failure.http(404) }
            return try await web.fetch(url)
        })
        updater.start(bundled: bundled(), previous: nil, directory: directory)
        let status = await settled(updater)
        XCTAssertEqual(status.result?.missingThumbs ?? -1, 0, "没有需要下次补的")
        XCTAssertEqual(status.result?.unavailableThumbs ?? -1, 1)
        XCTAssertEqual(status.step, "更新完成，6 个来源没取到，1 张预览图在来源处已经打不开")
        // 那一条没有预览图，提示词照常收进来
        let library = try XCTUnwrap(ImagePromptLibraryStore(directory: directory).load())
        XCTAssertEqual(library.items.count, 4)
        XCTAssertNil(library.items.first { $0.id == "case2" }?.image)
        XCTAssertEqual(library.items.first { $0.id == "case3" }?.image, "/library/thumbs/case3.jpg")
    }

    func testStartWhileRunningOnlyRunsOnce() async throws {
        let web = FakeWeb([
            awesome.raw + "/data/cases.json": Data(Self.cases.utf8),
            awesome.raw + "/data/style-library.json": Data(Self.style.utf8),
        ])
        let updater = ImagePromptUpdater(fetcher: { url in
            try await Task.sleep(nanoseconds: 150_000_000)
            return try await web.fetch(url)
        })
        let first = updater.start(bundled: bundled(), previous: nil, directory: directory)
        let second = updater.start(bundled: bundled(), previous: nil, directory: directory)
        XCTAssertEqual(second.startedAt, first.startedAt, "已经在更新：不另起一个")
        XCTAssertTrue(second.running)
        let status = await settled(updater)
        XCTAssertEqual(status.result?.total, 4)
        XCTAssertEqual(web.hits(awesome.raw + "/data/cases.json"), 1, "只跑了一遍")
        XCTAssertEqual(updater.status().running, false)
    }

    // MARK: 原图

    func testOriginalIsFetchedOnceAndCachedOnDisk() async throws {
        let web = FakeWeb([
            "https://example.test/case9.png": Self.image(width: 320, height: 200, alpha: true),
            awesome.raw + "/data/images/case2.jpg": Self.image(width: 640, height: 480),
            "https://example.test/broken.png": Data("<svg onload=alert(1)></svg>".utf8),
        ])
        let updater = ImagePromptUpdater(fetcher: { try await web.fetch($0) })
        var item = ImagePrompt(id: "case9", category: "cat-poster", title: "t", prompt: "p")
        item.original = "https://example.test/case9.png"

        let first = try await updater.original(for: item, directory: directory).get()
        XCTAssertEqual(first.url, "/library/originals/case9.png")
        XCTAssertEqual(first.width, 320)
        XCTAssertEqual(first.height, 200)
        // 再看一次：用取回来的那份，不再去来源取
        _ = try await updater.original(for: item, directory: directory).get()
        XCTAssertEqual(web.hits("https://example.test/case9.png"), 1)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: ImagePromptLibraryStore(directory: directory).originals.path).sorted(), ["case9.png"])

        // 随应用打包的案例没有记下地址：按缩略图的文件名到仓库里找，jpg 找不到再找 png
        var bundledItem = ImagePrompt(id: "case2", category: "cat-poster", title: "t", prompt: "p")
        bundledItem.source = "awesome"
        bundledItem.image = "/thumbs/case2.jpg"
        let fromRepo = try await updater.original(for: bundledItem, directory: directory).get()
        XCTAssertEqual(fromRepo.url, "/library/originals/case2.png", "按缩略图的文件名去找；存下来时按它实际的格式起名")
        XCTAssertEqual(fromRepo.width, 640)
        XCTAssertEqual(web.hits(awesome.raw + "/data/images/case2.jpg"), 1)

        // 取不回来的几种：不是图片、地址 404、这一条没有原图
        var broken = ImagePrompt(id: "b1", category: "c", title: "t", prompt: "p")
        broken.original = "https://example.test/broken.png"
        assertFailed(await updater.original(for: broken, directory: directory))
        var missing = ImagePrompt(id: "b2", category: "c", title: "t", prompt: "p")
        missing.original = "https://example.test/missing.jpg"
        assertFailed(await updater.original(for: missing, directory: directory))
        let none = ImagePrompt(id: "b3", category: "c", title: "t", prompt: "p")
        assertFailed(await updater.original(for: none, directory: directory))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: ImagePromptLibraryStore(directory: directory).originals.path).sorted(),
                       ["case2.png", "case9.png"], "不是图片的不留盘")
    }

    // MARK: 真实的仓库

    /// 有各家仓库的副本时（环境变量 CB_PROMPT_SOURCES 指向的目录，同 ImagePromptSourcesTests），把真实的文件合成一个库：
    /// 七家都要读出来，编号不撞车，提示词不重复，分类都对得上，随应用打包的缩略图不重新下载
    func testRealRepositoriesComposeIntoOneLibrary() throws {
        let root = ProcessInfo.processInfo.environment["CB_PROMPT_SOURCES"]
        guard let root, FileManager.default.fileExists(atPath: root) else { throw XCTSkip("没有设置 CB_PROMPT_SOURCES") }
        let copies: [String: [String]] = [
            "awesome": ["awesome/cases.json", "awesome/style-library.json"],
            "stl": ["stl/cases.json"],
            "gpt4o": ["gpt4o/README.md", "gpt4o/README_en.md"],
            "nano": ["nano/README.md", "nano/README_en.md"],
            "seedream": ["seedream/README.md"],
            "nbpro": ["zerolu/README.md"],
            "evolink": ["evolink/README.md"],
        ]
        let results = PromptSourceDefinition.all.map { definition -> (definition: PromptSourceDefinition, result: Result<ImportedPromptSource, Error>) in
            let files = (copies[definition.id] ?? []).compactMap { try? Data(contentsOf: URL(fileURLWithPath: root).appendingPathComponent($0)) }
            return (definition, Result { try ImagePromptLibraryBuilder.parse(definition, files: files) })
        }
        let bundledFile = URL(fileURLWithPath: #filePath)          // macos/Tests/CodingBalanceTests/
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/web/prompts.json")
        guard let data = try? Data(contentsOf: bundledFile), let bundled = try? JSONDecoder().decode(ImagePromptLibrary.self, from: data) else {
            throw XCTSkip("没有随应用打包的提示词库")
        }

        let plan = ImagePromptLibraryBuilder.plan(previous: nil, bundled: bundled, thumbsDirectory: directory, results: results)
        let library = plan.library
        let items: [ImagePrompt] = library.items
        let ids: [String] = items.map { $0.id }
        let keys: [String] = items.map { ImagePromptLibraryBuilder.dedupeKey($0.prompt) }
        let categoryIDs: Set<String> = Set(library.categories.map { $0.id })
        let bundledIDs: Set<String> = Set(bundled.items.filter { $0.source == "awesome" }.map { $0.id })
        let presets: [String] = bundled.items.filter { $0.source == nil }.map { $0.id }

        for report in plan.reports {
            print("来源 \(report.id)：收录 \(report.count)，新增 \(report.added)，更新 \(report.updated)，重复 \(report.duplicates)，失败 \(report.failed) \(report.note ?? "")")
        }
        let failed: [ImagePromptLibraryBuilder.SourceReport] = plan.reports.filter { $0.failed }
        XCTAssertTrue(failed.isEmpty, "七家都要读出来")
        XCTAssertGreaterThan(items.count, 1_200, "七家加起来")
        XCTAssertEqual(Set(ids).count, items.count, "编号不撞车")
        XCTAssertEqual(Set(keys).count, items.count, "提示词不重复")
        XCTAssertTrue(items.allSatisfy { categoryIDs.contains($0.category) }, "每一条的分类都在分类表里")

        let awesome: ImagePromptLibraryBuilder.SourceReport = plan.reports[0]
        XCTAssertGreaterThan(awesome.updated, 500, "随应用打包的案例都还在")
        let downloadsOfBundled: [String] = plan.downloads.map { $0.id }.filter { bundledIDs.contains($0) }
        XCTAssertTrue(downloadsOfBundled.isEmpty, "随应用打包的缩略图不重新下载；要下载的 \(plan.downloads.count) 张都是新来源的")
        let bundledItems: [ImagePrompt] = items.filter { bundledIDs.contains($0.id) }
        XCTAssertTrue(bundledItems.allSatisfy { $0.image == "/thumbs/" + $0.id + ".jpg" && !($0.original ?? "").isEmpty })
        let presetIDs: [String] = items.filter { $0.source == nil }.map { $0.id }
        XCTAssertEqual(presetIDs, presets, "预设照旧")
        XCTAssertEqual(library.templates.count, bundled.templates.count)

        var perCategory: [String: Int] = [:]
        for item in items { perCategory[item.category, default: 0] += 1 }
        let lines: [String] = perCategory.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
        print("分类：" + lines.joined(separator: " "))
        let withReference: Int = items.filter { $0.tags.contains("需要参考图") }.count
        let withImage: Int = items.filter { $0.image != nil }.count
        let bilingual: Int = items.filter { $0.prompt.contains("[English]") }.count
        print("要参考图 \(withReference)，带图 \(withImage)，带英文 \(bilingual)")
        let lengths: [Int] = items.map { $0.prompt.count }
        print("提示词长度：最长 \(lengths.max() ?? 0) 字，平均 \(lengths.reduce(0, +) / items.count) 字")
        let encoded: Data = try JSONEncoder().encode(library)
        print("库的大小：\(encoded.count / 1_024) KB")

        let started = Date()
        for query in ["海报 咖啡", "logo", "信息图", "portrait"] {
            XCTAssertFalse(ImagePromptSearch.search(library.items, library: library, favorites: [], query: ImagePromptSearch.Query(text: query)).isEmpty, query)
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.5, "一千多条上的检索不能慢")
    }

    /// 下载时限到了就不再开始新的：没下载到的报出来，下次更新时补上
    func testDownloadBudgetStopsQueuingAndReportsMissingThumbs() async throws {
        let numbers = 10...21
        let cases = numbers.map { (number: Int) in
            #"{"id":\#(number),"title":"案例 \#(number)","image":"/images/case\#(number).jpg","category":"Poster","styles":["Poster"],"prompt":"poster number \#(number) with neon lights"}"#
        }.joined(separator: ",")
        var files = [awesome.raw + "/data/cases.json": Data("{\"cases\":[\(cases)]}".utf8),
                     awesome.raw + "/data/style-library.json": Data(Self.style.utf8)]
        for number in numbers { files[awesome.raw + "/data/images/case\(number).jpg"] = Self.image(width: 300, height: 200) }
        let web = FakeWeb(files)
        let updater = ImagePromptUpdater(fetcher: { url in
            if url.pathExtension == "jpg" { try await Task.sleep(nanoseconds: 250_000_000) }
            return try await web.fetch(url)
        }, downloadBudget: 0.1)
        updater.start(bundled: bundled(), previous: nil, directory: directory)
        let status = await settled(updater)
        XCTAssertEqual(status.result?.total, numbers.count + 1, "十二条案例加一条预设")
        // 同时下载 8 张，每张要 0.25 秒：0.1 秒的时限一到，排在前 8 张之后的 4 张不再开始
        XCTAssertEqual(status.result?.missingThumbs, 4)
        XCTAssertTrue(status.step.contains("4 张缩略图没下载到") == true, status.step)
        let store = ImagePromptLibraryStore(directory: directory)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: store.thumbs.path).count, 8)
        let library = try XCTUnwrap(store.load())
        XCTAssertEqual(library.items.filter { $0.image == nil }.map { $0.id }, ["case18", "case19", "case20", "case21", "l1"], "没下载到的不留破图；预设本来就没有图")
        // 下一次更新：只补缺的那 4 张
        let second = ImagePromptUpdater(fetcher: { try await web.fetch($0) }, downloadBudget: 30)
        second.start(bundled: bundled(), previous: library, directory: directory)
        let again = await settled(second)
        XCTAssertEqual(again.result?.missingThumbs ?? 0, 0)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: store.thumbs.path).count, numbers.count)
        XCTAssertEqual(store.load()?.items.filter { $0.image == nil }.map { $0.id }, ["l1"])
    }

    /// 有一张第一次没取到：同一次更新里再试一轮
    func testFailedDownloadsAreRetriedOnce() async throws {
        let web = FakeWeb([
            awesome.raw + "/data/cases.json": Data(Self.cases.utf8),
            awesome.raw + "/data/style-library.json": Data(Self.style.utf8),
            awesome.raw + "/data/images/case2.jpg": Self.image(width: 900, height: 600),
            awesome.raw + "/data/images/case3.png": Self.image(width: 900, height: 600),
        ])
        let attempts = Counter()
        let updater = ImagePromptUpdater(fetcher: { url in
            // 案例 3 的图第一次连接一直不出数据，第二次才有
            if url.lastPathComponent == "case3.png", attempts.next() == 1 { throw ImagePromptUpdater.Failure.empty }
            return try await web.fetch(url)
        }, downloadBudget: 30)
        updater.start(bundled: bundled(), previous: nil, directory: directory)
        let status = await settled(updater)
        XCTAssertEqual(status.result?.missingThumbs ?? 0, 0)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: ImagePromptLibraryStore(directory: directory).thumbs.path).sorted(), ["case2.jpg", "case3.jpg"])
        XCTAssertEqual(attempts.current, 2, "没取到的那张又取了一次")
    }

    /// 收集写下来的日志行（更新在后台线程上写）
    private final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var value: [String] = []

        var all: [String] {
            lock.lock()
            defer { lock.unlock() }
            return value
        }

        func append(_ line: String) {
            lock.lock()
            value.append(line)
            lock.unlock()
        }
    }

    /// 记次数
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        var current: Int {
            lock.lock()
            defer { lock.unlock() }
            return value
        }

        func next() -> Int {
            lock.lock()
            defer { lock.unlock() }
            value += 1
            return value
        }
    }

    /// 真的联网更新一次（环境变量 CB_PROMPT_LIVE=1 才跑）：会下载几百 MB 的图片，放进临时目录。
    /// 用来确认从 URLSession 出去、带着浏览器的 User-Agent，GitHub 与各家的图床都取得到
    func testLiveUpdateFromTheRealRepositories() async throws {
        guard ProcessInfo.processInfo.environment["CB_PROMPT_LIVE"] == "1" else { throw XCTSkip("没有设置 CB_PROMPT_LIVE") }
        let bundledFile = URL(fileURLWithPath: #filePath)          // macos/Tests/CodingBalanceTests/
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/web/prompts.json")
        guard let data = try? Data(contentsOf: bundledFile), let bundled = try? JSONDecoder().decode(ImagePromptLibrary.self, from: data) else {
            throw XCTSkip("没有随应用打包的提示词库")
        }
        // 与应用里一样可以走网络代理：CB_PROMPT_PROXY 指定（这个网络直连 GitHub 时个别连接会一直不出数据）
        let updater = ImagePromptUpdater(proxyURL: ProcessInfo.processInfo.environment["CB_PROMPT_PROXY"],
                                          log: { print("LIVE 日志：\($0)") })
        let started = ProcessInfo.processInfo.systemUptime
        updater.start(bundled: bundled, previous: nil, directory: directory)
        var status = updater.status()
        while status.running && ProcessInfo.processInfo.systemUptime - started < 1_500 {
            try await Task.sleep(nanoseconds: 5_000_000_000)
            status = updater.status()
        }
        for source in status.sources {
            print("LIVE \(source.id)：\(source.status) 收录 \(source.count ?? -1) 新增 \(source.added ?? -1) 更新 \(source.updated ?? -1) 重复 \(source.duplicates ?? -1) \(source.note ?? "")")
        }
        print("LIVE 用时 \(Int(ProcessInfo.processInfo.systemUptime - started)) 秒，\(status.step) \(status.error ?? "")")
        let result = try XCTUnwrap(status.result, status.error ?? "更新没有跑完")
        XCTAssertLessThan(result.failedSources.count, 2, "最多一家取不到：\(result.failedSources)")
        XCTAssertEqual(result.failedSources.isEmpty, true, "七家都要能取到")
        let store = ImagePromptLibraryStore(directory: directory)
        let library = try XCTUnwrap(store.load())
        let thumbs = (try? FileManager.default.contentsOfDirectory(atPath: store.thumbs.path)) ?? []
        let imported = library.items.filter { $0.image?.hasPrefix(ImagePromptLibraryBuilder.thumbsPrefix) == true }
        print("LIVE 一共 \(library.items.count) 条，要下载缩略图的 \(result.added) 条，落盘的缩略图 \(thumbs.count) 张，没下载到 \(result.missingThumbs ?? -1) 张，来源处打不开 \(result.unavailableThumbs ?? -1) 张")
        XCTAssertGreaterThanOrEqual(thumbs.count, Int(Double(imported.count) * 0.8), "下载到的缩略图少了：\(thumbs.count) / \(imported.count)")
        // 没下载到的那几条（写库时去掉了预览图）是哪些、地址在哪，方便逐个去查
        let missing = library.items.filter { $0.image == nil && $0.original?.isEmpty == false }
        print("LIVE 没下载到的：\(missing.map { "\($0.id)「\($0.title)」\($0.original ?? "")" })")
    }

    /// 收更新完交出来的库
    private final class FinishedLibraries: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var items: [ImagePromptLibrary] = []

        func append(_ library: ImagePromptLibrary) {
            lock.lock()
            items.append(library)
            lock.unlock()
        }
    }
}

private func assertFailed<T>(_ result: Result<T, Error>, file: StaticString = #filePath, line: UInt = #line) {
    if case .success = result { XCTFail("应该失败", file: file, line: line) }
}
