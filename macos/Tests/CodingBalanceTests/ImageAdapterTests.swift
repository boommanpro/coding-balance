import XCTest
@testable import CodingBalance

/// 适配器与统一模型：某一家供应商的格式只在适配器里翻译，这里核对翻译结果
final class ImageAdapterTests: XCTestCase {
    private var catalog: Data { Data(ImageFixtures.veniceCatalog.utf8) }

    private func body(_ data: Data) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    // MARK: Venice 目录

    func testVeniceCatalogMapsToUnifiedSpecs() {
        let specs = VeniceImageAdapter().modelSpecs(fromCatalog: catalog)
        XCTAssertEqual(specs.map(\.model), ["gpt-image-2-5-flare", "flux-2-pro", "venice-sd35"])
        let flare = specs[0]
        XCTAssertEqual(flare.provider, .venice)
        XCTAssertEqual(flare.ref, "venice/gpt-image-2-5-flare")
        XCTAssertEqual(flare.name, "GPT Image 2.5 Flare")
        XCTAssertEqual(flare.sizing, .tiered(aspects: ["1:1", "16:9", "9:16"], tiers: ["1K", "2K", "4K"],
                                             defaultAspect: "1:1", defaultTier: "1K"))
        XCTAssertEqual(flare.qualities, ["low", "medium", "high"])
        XCTAssertTrue(flare.recommended, "Venice 推荐的默认模型")
        XCTAssertTrue(flare.supportsNegativePrompt)
        XCTAssertTrue(flare.supportsSeed)
        XCTAssertEqual(flare.maxVariants, 4)
        XCTAssertEqual(flare.promptLimit, 10_000)
        XCTAssertEqual(flare.traits, ["fastest"])
        XCTAssertEqual(flare.pricing, "1K $0.03–$0.07 · 2K $0.15 · 4K $0.23")
        XCTAssertEqual(specs[1].qualities, [], "Venice 目录明确说明这个模型没有质量档位")

        XCTAssertEqual(specs[1].sizing, .aspect(ratios: ["1:1", "16:9"], defaultRatio: "1:1"))
        XCTAssertEqual(specs[1].pricing, "$0.03/张")
        XCTAssertFalse(specs[1].recommended)

        XCTAssertEqual(specs[2].sizing, .pixel(minSide: 256, maxSide: 1280, divisor: 16, defaultWidth: 1024, defaultHeight: 1024))
        XCTAssertEqual(specs[2].steps, ImageStepRange(defaultSteps: 25, max: 30))
    }

    func testVeniceCatalogIgnoresBrokenEntries() {
        XCTAssertTrue(VeniceImageAdapter().modelSpecs(fromCatalog: Data("not json".utf8)).isEmpty)
        let duplicate = #"{"data":[{"id":"a"},{"id":"a"},{"offline":true,"id":"b"}]}"#
        let specs = VeniceImageAdapter().modelSpecs(fromCatalog: Data(duplicate.utf8))
        XCTAssertEqual(specs.map(\.model), ["a", "b"], "重复的模型只留一个")
        XCTAssertTrue(specs[1].offline)
    }

    // MARK: Venice 请求

    func testVeniceRequestTranslatesUnifiedFields() throws {
        let adapter = VeniceImageAdapter()
        let spec = try XCTUnwrap(adapter.modelSpecs(fromCatalog: catalog).first)
        var request = ImageRequest(model: "venice/gpt-image-2-5-flare", prompt: "a cat")
        request.count = 2
        request.aspectRatio = "16:9"
        request.resolution = "2K"
        request.quality = "low"
        request.format = "webp"
        request.seed = 42
        request.negativePrompt = "blurry"
        request.params = ["steps": 99, "cfg_scale": 7.5, "style_preset": "Anime", "bogus": 1]

        let native = try adapter.upstreamRequest(request, model: spec)
        XCTAssertEqual(native.path, "/image/generate")
        let json = try body(native.body)
        XCTAssertEqual(json["model"] as? String, "gpt-image-2-5-flare", "前缀去掉，只发模型名")
        XCTAssertEqual(json["prompt"] as? String, "a cat")
        XCTAssertEqual(json["variants"] as? Int, 2)
        XCTAssertEqual(json["aspect_ratio"] as? String, "16:9")
        XCTAssertEqual(json["resolution"] as? String, "2K")
        XCTAssertEqual(json["quality"] as? String, "low")
        XCTAssertEqual(json["format"] as? String, "webp")
        XCTAssertEqual(json["seed"] as? Int, 42)
        XCTAssertEqual(json["negative_prompt"] as? String, "blurry")
        // 这个模型没有 steps 约束：不透传；认识的其他参数原样给；不认识的丢掉
        XCTAssertNil(json["steps"])
        XCTAssertEqual(json["cfg_scale"] as? Double, 7.5)
        XCTAssertEqual(json["style_preset"] as? String, "Anime")
        XCTAssertNil(json["bogus"])
        XCTAssertEqual(json["hide_watermark"] as? Bool, false)
        XCTAssertEqual(json["safe_mode"] as? Bool, false)
    }

    func testVeniceRequestFallsBackToModelDefaults() throws {
        let adapter = VeniceImageAdapter()
        let spec = try XCTUnwrap(adapter.modelSpecs(fromCatalog: catalog).first)
        var request = ImageRequest(prompt: "x")
        request.aspectRatio = "7:3"     // 不支持的比例
        request.resolution = "8K"       // 不支持的档位
        request.quality = "ultra"       // 不支持的质量
        request.count = 99              // 超过上限
        let json = try body(adapter.upstreamRequest(request, model: spec).body)
        XCTAssertEqual(json["aspect_ratio"] as? String, "1:1")
        XCTAssertEqual(json["resolution"] as? String, "1K")
        XCTAssertNil(json["quality"])
        XCTAssertEqual(json["variants"] as? Int, 4)
        XCTAssertEqual(json["format"] as? String, "png")
    }

    func testVenicePixelModelSnapsSizeAndSteps() throws {
        let adapter = VeniceImageAdapter()
        let spec = try XCTUnwrap(adapter.modelSpecs(fromCatalog: catalog).last)
        var request = ImageRequest(prompt: "x")
        request.width = 1000
        request.height = 2000
        request.params = ["steps": 80]
        let json = try body(adapter.upstreamRequest(request, model: spec).body)
        XCTAssertEqual(json["width"] as? Int, 992, "按 16 对齐")
        XCTAssertEqual(json["height"] as? Int, 1280, "不超过上限")
        XCTAssertEqual(json["steps"] as? Int, 30, "不超过模型的上限")
        XCTAssertNil(json["aspect_ratio"])
        XCTAssertNil(json["resolution"])
    }

    func testAdapterRefusesModelOfAnotherProvider() throws {
        let spec = try XCTUnwrap(VeniceImageAdapter().modelSpecs(fromCatalog: catalog).first)
        XCTAssertThrowsError(try OpenAIImagesAdapter(provider: .ark).upstreamRequest(ImageRequest(prompt: "x"), model: spec))
    }

    // MARK: Venice 响应

    func testVeniceResponseIsParsed() throws {
        let result = try VeniceImageAdapter().parseResponse(Data(ImageFixtures.veniceGenerate(seed: 9).utf8))
        XCTAssertEqual(result.images, [ImageFixtures.pngData])
        XCTAssertEqual(result.format, "png")
        XCTAssertEqual(result.seed, 9)
        XCTAssertEqual(result.inferenceMs, 1234)
    }

    func testVeniceResponseVariantsAndFailures() throws {
        let two = try VeniceImageAdapter().parseResponse(Data(ImageFixtures.veniceGenerate(images: [ImageFixtures.pngBase64, ImageFixtures.pngBase64], seed: nil).utf8))
        XCTAssertEqual(two.images.count, 2)
        XCTAssertNil(two.seed)
        XCTAssertThrowsError(try VeniceImageAdapter().parseResponse(Data("<html>502</html>".utf8)))
        XCTAssertTrue(try VeniceImageAdapter().parseResponse(Data(#"{"images":[]}"#.utf8)).isEmpty)
        XCTAssertTrue(try VeniceImageAdapter().parseResponse(Data(#"{"images":["!!!not base64!!!"]}"#.utf8)).isEmpty)
    }

    // MARK: OpenAI 形状的适配器

    func testOpenAIAdapterListsImageModelsFromAppCatalog() throws {
        let adapter = OpenAIImagesAdapter(provider: .ark)
        let specs = adapter.modelSpecs(fromModels: [ImageFixtures.imageModel("seedream-x"),
                                                   ImageFixtures.imageModel("kimi-text", modality: .text),
                                                   ImageFixtures.imageModel("seedream-x")])
        XCTAssertEqual(specs.map(\.model), ["seedream-x"], "只要图片模型，重复的去掉")
        XCTAssertEqual(specs[0].provider, .ark)
        XCTAssertEqual(specs[0].sizing, .freeform, "能力未知时不约束尺寸")
        XCTAssertEqual(specs[0].pricing, "0.04 元/张")
        XCTAssertTrue(adapter.modelSpecs(fromCatalog: catalog).isEmpty, "这家没有目录接口")
    }

    func testOpenAIAdapterPassesUnifiedShapeThrough() throws {
        let adapter = OpenAIImagesAdapter(provider: .ark)
        let spec = try XCTUnwrap(adapter.modelSpecs(fromModels: [ImageFixtures.imageModel("seedream-x")]).first)
        var request = ImageRequest(prompt: "a cat")
        request.count = 2
        request.width = 1024
        request.height = 768
        request.quality = "hd"
        request.format = "png"
        request.params = ["watermark": false, "model": "hacked"]
        let native = try adapter.upstreamRequest(request, model: spec)
        XCTAssertEqual(native.path, "/images/generations")
        let json = try body(native.body)
        XCTAssertEqual(json["model"] as? String, "seedream-x", "params 不能覆盖 model")
        XCTAssertEqual(json["prompt"] as? String, "a cat")
        XCTAssertEqual(json["n"] as? Int, 2)
        XCTAssertEqual(json["size"] as? String, "1024x768")
        XCTAssertEqual(json["quality"] as? String, "hd")
        XCTAssertEqual(json["output_format"] as? String, "png")
        XCTAssertEqual(json["response_format"] as? String, "b64_json", "默认要内联内容")
        XCTAssertEqual(json["watermark"] as? Bool, false)
    }

    func testOpenAIAdapterParsesInlineAndRemoteImages() throws {
        let adapter = OpenAIImagesAdapter(provider: .ark)
        let inline = try adapter.parseResponse(Data(ImageFixtures.openAIGenerate().utf8))
        XCTAssertEqual(inline.images, [ImageFixtures.pngData])
        XCTAssertTrue(inline.remoteURLs.isEmpty)
        let remote = try adapter.parseResponse(Data(#"{"data":[{"url":"https://img.example/a.png"}]}"#.utf8))
        XCTAssertTrue(remote.images.isEmpty)
        XCTAssertEqual(remote.remoteURLs.map(\.absoluteString), ["https://img.example/a.png"])
        XCTAssertThrowsError(try adapter.parseResponse(Data(#"{"error":"bad"}"#.utf8)))
    }

    // MARK: 统一请求的 JSON 形状

    func testImageRequestReadsOpenAIFieldsAndExtensions() throws {
        let json: [String: Any] = ["model": "venice/gpt-image-2-5-flare", "prompt": "a cat", "n": 2, "size": "1024x768",
                                   "quality": "high", "response_format": "b64_json", "negative_prompt": "dog",
                                   "seed": 5, "format": "png", "params": ["steps": 20]]
        let request = try ImageRequest(json: json)
        XCTAssertEqual(request.model, "venice/gpt-image-2-5-flare")
        XCTAssertEqual(request.prompt, "a cat")
        XCTAssertEqual(request.count, 2)
        XCTAssertEqual(request.width, 1024)
        XCTAssertEqual(request.height, 768)
        XCTAssertEqual(request.quality, "high")
        XCTAssertEqual(request.responseFormat, "b64_json")
        XCTAssertEqual(request.negativePrompt, "dog")
        XCTAssertEqual(request.seed, 5)
        XCTAssertEqual(request.format, "png")
        XCTAssertEqual(request.params["steps"] as? Int, 20)

        let ratio = try ImageRequest(json: ["prompt": "x", "size": "16:9"])
        XCTAssertEqual(ratio.aspectRatio, "16:9", "size 写成比例也接受")
        let auto = try ImageRequest(json: ["prompt": "x", "size": "auto", "n": "3"])
        XCTAssertNil(auto.width)
        XCTAssertEqual(auto.count, 3, "数字写成字符串也接受")
        XCTAssertThrowsError(try ImageRequest(json: ["model": "m"]), "缺少 prompt")
        XCTAssertThrowsError(try ImageRequest(json: ["prompt": "   "]), "prompt 全是空白")
    }

    // MARK: 给界面用的 JSON

    func testSpecJSONFlattensSizingWithMode() throws {
        let specs = VeniceImageAdapter().modelSpecs(fromCatalog: catalog)
        let object = ImageRoutes.jsonObject(for: specs[0])
        XCTAssertEqual(object["model"] as? String, "gpt-image-2-5-flare")
        XCTAssertEqual(object["provider"] as? String, "venice")
        XCTAssertEqual(object["qualities"] as? [String], ["low", "medium", "high"])
        XCTAssertEqual(object["recommended"] as? Bool, true)
        let sizing = try XCTUnwrap(object["sizing"] as? [String: Any])
        XCTAssertEqual(sizing["mode"] as? String, "tiered")
        XCTAssertEqual(sizing["aspects"] as? [String], ["1:1", "16:9", "9:16"])
        XCTAssertEqual(sizing["tiers"] as? [String], ["1K", "2K", "4K"])
        XCTAssertEqual(sizing["defaultAspect"] as? String, "1:1")

        let pixel = try XCTUnwrap(ImageRoutes.jsonObject(for: specs[2])["sizing"] as? [String: Any])
        XCTAssertEqual(pixel["mode"] as? String, "pixel")
        XCTAssertEqual(pixel["divisor"] as? Int, 16)
        let freeform = ImageRoutes.jsonObject(for: ImageModelSpec(provider: .ark, model: "m", name: "m", sizing: .freeform))
        XCTAssertEqual((freeform["sizing"] as? [String: Any])?["mode"] as? String, "freeform")
    }

    func testImageFormatDetection() {
        XCTAssertEqual(ImageFormat.detect(ImageFixtures.pngData), "png")
        XCTAssertEqual(ImageFormat.detect(Data([0xFF, 0xD8, 0xFF, 0xE0, 0, 0, 0, 0, 0, 0, 0, 0])), "jpeg")
        XCTAssertEqual(ImageFormat.detect(Data("RIFF1234WEBPVP8 ".utf8)), "webp")
        XCTAssertNil(ImageFormat.detect(Data([0x00, 0x01])))
        XCTAssertEqual(ImageFormat.fileExtension("jpeg"), "jpg")
        XCTAssertEqual(ImageFormat.fileExtension("PNG"), "png")
    }
}
