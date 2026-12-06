import XCTest
@testable import CodingBalance

/// 适配器与统一模型：某一家供应商的格式只在适配器里翻译，这里核对翻译结果
final class ImageAdapterTests: XCTestCase {
    private var catalog: Data { Data(ImageFixtures.veniceCatalog.utf8) }
    /// 生图目录之外再给一份编辑模型目录
    private var editCatalogs: [String: Data] {
        let adapter = VeniceImageAdapter()
        return [adapter.extraCatalogPaths[0]: Data(ImageFixtures.veniceEditCatalog.utf8)]
    }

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

    // MARK: 引用图：能力

    /// 生图模型目录里没有引用图的信息，要拿同族的编辑模型目录补上
    func testVeniceCatalogGainsReferenceCapabilityFromEditCatalog() {
        let adapter = VeniceImageAdapter()
        XCTAssertEqual(adapter.extraCatalogPaths, ["/models?type=inpaint"])
        let extras = editCatalogs
        let specs = adapter.modelSpecs(fromCatalog: catalog, extraCatalogs: extras)
        // 同族有能用的编辑模型：最多带几张、能不能沿用首图比例，都来自编辑模型的目录
        XCTAssertEqual(specs[0].references, ImageReferenceCapability(limit: 16, via: "gpt-image-2-5-flare-edit", autoAspect: true,
                                                                     omits: VeniceImageAdapter.editOmits))
        // 没有同族编辑模型、也不支持风格参考：明确不支持，与「没有声明」区分开
        XCTAssertEqual(specs[1].references, ImageReferenceCapability(limit: 0))
        // 同族的编辑模型离线了，同样不算
        XCTAssertEqual(specs[2].references, ImageReferenceCapability(limit: 0))
        // 编辑模型目录拉不到：不知道谁能带图，先都按不支持处理；主目录照常可用
        let withoutEdits = adapter.modelSpecs(fromCatalog: catalog)
        XCTAssertEqual(withoutEdits.map(\.model), specs.map(\.model))
        XCTAssertTrue(withoutEdits.allSatisfy { $0.references == ImageReferenceCapability(limit: 0) })
    }

    func testVeniceEditModelIsFoundBySuffixAliasAndWithoutTextToImage() throws {
        let generate = """
        {"data":[{"id":"wan-2-7-pro-text-to-image"},{"id":"kling-v4-text-to-image"},{"id":"grok-imagine-image"},{"id":"flux-2-pro"}]}
        """
        let edit = """
        {"data":[{"id":"wan-2-7-pro-edit","model_spec":{"constraints":{"maxInputImages":9}}},
                 {"id":"kling-v4-image-edit","model_spec":{"constraints":{"maxInputImages":10}}},
                 {"id":"grok-imagine-edit","model_spec":{"constraints":{}}}]}
        """
        let specs = VeniceImageAdapter().modelSpecs(fromCatalog: Data(generate.utf8),
                                                    extraCatalogs: ["/models?type=inpaint": Data(edit.utf8)])
        let vias = specs.map { $0.references?.via }
        XCTAssertEqual(vias, ["wan-2-7-pro-edit", "kling-v4-image-edit", "grok-imagine-edit", nil],
                       "先按「模型名-edit」找；带 text-to-image 的去掉再找；对不上的查别名表")
        XCTAssertEqual(specs[0].references?.limit, 9)
        XCTAssertEqual(specs[2].references?.limit, VeniceImageAdapter.defaultEditInputs, "目录没写最多几张时用默认值")
    }

    func testVeniceStyleReferenceCapability() throws {
        let spec = try XCTUnwrap(VeniceImageAdapter().modelSpecs(fromCatalog: Data(ImageFixtures.veniceStyleCatalog.utf8)).first)
        XCTAssertEqual(spec.references, ImageReferenceCapability(limit: 3, strength: true))
    }

    func testSpecJSONIncludesReferenceCapability() throws {
        let extras = editCatalogs
        let specs = VeniceImageAdapter().modelSpecs(fromCatalog: catalog, extraCatalogs: extras)
        let references = try XCTUnwrap(ImageRoutes.jsonObject(for: specs[0])["references"] as? [String: Any])
        XCTAssertEqual(references["limit"] as? Int, 16)
        XCTAssertEqual(references["via"] as? String, "gpt-image-2-5-flare-edit")
        XCTAssertEqual(references["autoAspect"] as? Bool, true)
        XCTAssertEqual(references["strength"] as? Bool, false)
        XCTAssertEqual(references["omits"] as? [String], VeniceImageAdapter.editOmits)
        XCTAssertEqual((ImageRoutes.jsonObject(for: specs[1])["references"] as? [String: Any])?["limit"] as? Int, 0,
                       "明确不支持的模型也带着 references，界面据此提示")
    }

    // MARK: 引用图：请求

    func testVeniceRequestWithReferencesSwitchesToTheSiblingEditModel() throws {
        let adapter = VeniceImageAdapter()
        let extras = editCatalogs
        let spec = try XCTUnwrap(adapter.modelSpecs(fromCatalog: catalog, extraCatalogs: extras).first)
        var request = ImageRequest(prompt: "put a red hat on the cat")
        request.references = [ImageReference(data: ImageFixtures.pngData),
                              ImageReference(url: URL(string: "https://img.example/ref.png")!)]
        request.aspectRatio = "auto"
        request.resolution = "2K"
        request.quality = "low"
        request.format = "webp"
        request.seed = 42
        request.negativePrompt = "dog"
        request.params = ["safe_mode": true, "hide_watermark": true, "steps": 5]

        let native = try adapter.upstreamRequest(request, model: spec)
        XCTAssertEqual(native.path, "/image/multi-edit")
        XCTAssertEqual(native.contentType, "application/json")
        XCTAssertTrue(native.binaryResponse, "这个接口成功时直接回图片文件")
        let json = try body(native.body)
        XCTAssertEqual(json["modelId"] as? String, "gpt-image-2-5-flare-edit", "切到同族的编辑模型")
        let images = try XCTUnwrap(json["images"] as? [String])
        XCTAssertEqual(images.count, 2)
        XCTAssertEqual(images[0], "data:image/png;base64," + ImageFixtures.pngBase64, "字节形式写成 data URL")
        XCTAssertEqual(images[1], "https://img.example/ref.png", "网址形式的原样交给上游")
        XCTAssertEqual(json["prompt"] as? String, "put a red hat on the cat")
        XCTAssertEqual(json["aspect_ratio"] as? String, "auto")
        XCTAssertEqual(json["resolution"] as? String, "2K")
        XCTAssertEqual(json["quality"] as? String, "low")
        XCTAssertEqual(json["output_format"] as? String, "webp")
        XCTAssertEqual(json["safe_mode"] as? Bool, true)
        // 这个接口对字段有白名单：种子、负面提示词、采样参数、水印一个都不能带
        XCTAssertEqual(Set(json.keys), ["modelId", "prompt", "images", "output_format", "aspect_ratio", "resolution", "quality", "safe_mode"])

        // 没给的尺寸与质量不硬塞；没说安全模式时与文生图一致，默认关
        request.aspectRatio = nil
        request.resolution = nil
        request.quality = nil
        request.params = [:]
        let minimal = try body(adapter.upstreamRequest(request, model: spec).body)
        XCTAssertNil(minimal["aspect_ratio"], "不指定就沿用首图的宽高比")
        XCTAssertNil(minimal["resolution"])
        XCTAssertNil(minimal["quality"])
        XCTAssertEqual(minimal["safe_mode"] as? Bool, false)
    }

    func testVeniceRequestWithStyleReferencesStaysOnGenerate() throws {
        let adapter = VeniceImageAdapter()
        let spec = try XCTUnwrap(adapter.modelSpecs(fromCatalog: Data(ImageFixtures.veniceStyleCatalog.utf8)).first)
        var request = ImageRequest(prompt: "x")
        request.references = [ImageReference(data: ImageFixtures.pngData, strength: 0.4)]
        request.count = 2
        request.aspectRatio = "16:9"
        let native = try adapter.upstreamRequest(request, model: spec)
        XCTAssertEqual(native.path, "/image/generate")
        XCTAssertFalse(native.binaryResponse)
        let json = try body(native.body)
        XCTAssertEqual(json["model"] as? String, "krea-v2-large", "风格参考不换模型")
        XCTAssertEqual(json["variants"] as? Int, 2, "其余参数照常")
        XCTAssertEqual(json["aspect_ratio"] as? String, "16:9")
        let references = try XCTUnwrap(json["style_references"] as? [[String: Any]])
        XCTAssertEqual(references.count, 1)
        XCTAssertEqual(references[0]["image"] as? String, "data:image/png;base64," + ImageFixtures.pngBase64)
        XCTAssertEqual(references[0]["strength"] as? Double, 0.4)
    }

    func testAdapterRefusesReferencesForModelThatCannotTakeThem() throws {
        // 没有编辑模型目录时这个模型不支持引用图；正常流程里整理请求那一步就会拦下
        let spec = try XCTUnwrap(VeniceImageAdapter().modelSpecs(fromCatalog: catalog).first)
        var request = ImageRequest(prompt: "x")
        request.references = [ImageReference(data: ImageFixtures.pngData)]
        XCTAssertThrowsError(try VeniceImageAdapter().upstreamRequest(request, model: spec)) { error in
            guard case ImageAdapterError.referencesUnsupported(let model) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(model, "venice/gpt-image-2-5-flare")
        }
    }

    func testOpenAIAdapterSendsReferencesAsMultipartEdit() throws {
        let adapter = OpenAIImagesAdapter(provider: .ark)
        let spec = try XCTUnwrap(adapter.modelSpecs(fromModels: [ImageFixtures.imageModel("seedream-x")]).first)
        XCTAssertNil(spec.references, "这家没有声明引用图能力，带不带交给上游判断")

        var request = ImageRequest(prompt: "a cat")
        request.references = [ImageReference(data: ImageFixtures.pngData), ImageReference(data: ImageFixtures.jpegData)]
        request.width = 1024
        request.height = 768
        let native = try adapter.upstreamRequest(request, model: spec)
        XCTAssertEqual(native.path, "/images/edits")
        XCTAssertFalse(native.binaryResponse)
        let boundary = try XCTUnwrap(native.contentType.components(separatedBy: "boundary=").last)
        XCTAssertEqual(native.contentType, "multipart/form-data; boundary=\(boundary)")
        let form = String(decoding: native.body, as: UTF8.self)
        XCTAssertTrue(form.hasPrefix("--\(boundary)\r\n"))
        XCTAssertTrue(form.hasSuffix("--\(boundary)--\r\n"))
        for expected in ["name=\"model\"\r\n\r\nseedream-x\r\n", "name=\"prompt\"\r\n\r\na cat\r\n", "name=\"size\"\r\n\r\n1024x768\r\n"] {
            XCTAssertTrue(form.contains(expected), "表单里缺 \(expected)")
        }
        // 第一张是底图 image，其余是 image[]；文件类型按内容判断
        XCTAssertTrue(form.contains("name=\"image\"; filename=\"reference-1.png\"\r\nContent-Type: image/png\r\n\r\n"))
        XCTAssertTrue(form.contains("name=\"image[]\"; filename=\"reference-2.jpg\"\r\nContent-Type: image/jpeg\r\n\r\n"))
        XCTAssertTrue(native.body.range(of: ImageFixtures.pngData) != nil)
        XCTAssertTrue(native.body.range(of: ImageFixtures.jpegData) != nil)

        // 这个接口只收得了文件内容
        request.references = [ImageReference(url: URL(string: "https://img.example/a.png")!)]
        XCTAssertThrowsError(try adapter.upstreamRequest(request, model: spec)) { error in
            guard case ImageAdapterError.urlReferencesUnsupported = error else { return XCTFail("\(error)") }
        }
        // 不带引用图时照旧走文生图
        request.references = []
        XCTAssertEqual(try adapter.upstreamRequest(request, model: spec).path, "/images/generations")
    }

    func testBinaryResponseBecomesAnImage() throws {
        let adapter = VeniceImageAdapter()
        let result = try adapter.parseBinaryResponse(ImageFixtures.jpegData, headers: [])
        XCTAssertEqual(result.images, [ImageFixtures.jpegData])
        XCTAssertEqual(result.format, "jpeg")
        // 成功状态但内容不是图片（比如包着错误信息的 JSON）
        XCTAssertThrowsError(try adapter.parseBinaryResponse(Data(#"{"error":"nope"}"#.utf8), headers: []))
    }

    // MARK: 引用图：请求里的写法

    func testReferencesAreReadFromImagesAndImage() throws {
        // 先 images 后 image；image 可以是单个，也可以是数组
        let parsed = try ImageRequest.references(in: ["images": ["data:image/png;base64,\(ImageFixtures.pngBase64)",
                                                                 "https://img.example/a.png"] as [Any],
                                                  "image": ImageFixtures.jpegBase64])
        XCTAssertEqual(parsed.count, 3)
        XCTAssertEqual(parsed[0], ImageReference(data: ImageFixtures.pngData), "data URL")
        XCTAssertEqual(parsed[0].format, "png")
        XCTAssertEqual(parsed[1], ImageReference(url: URL(string: "https://img.example/a.png")!), "http(s) 地址")
        XCTAssertNil(parsed[1].format, "网址形式的还不知道内容")
        XCTAssertNil(parsed[1].data)
        XCTAssertEqual(parsed[2].format, "jpeg", "裸 base64")

        let pair: [String: Any] = ["image": [ImageFixtures.pngBase64, ImageFixtures.jpegBase64]]
        XCTAssertEqual(try ImageRequest.references(in: pair).map(\.format), ["png", "jpeg"])
        let nulls: [String: Any] = ["image": NSNull(), "images": [NSNull()]]
        XCTAssertTrue(try ImageRequest.references(in: nulls).isEmpty, "没填的 null 当没有")
        let request = try ImageRequest(json: ["prompt": "x", "images": [ImageFixtures.pngBase64]])
        XCTAssertEqual(request.references.count, 1, "HTTP 接口的请求体与 MCP 的参数名一致")
    }

    func testReferenceCanBeALocalFileOrAnObjectWithStrength() throws {
        let file = temporaryDirectory().appendingPathComponent("ref.png")
        try ImageFixtures.pngData.write(to: file)
        XCTAssertEqual(try ImageRequest.references(in: ["image": file.path]), [ImageReference(data: ImageFixtures.pngData)])
        // 软链接指向的也是普通文件
        let link = file.deletingLastPathComponent().appendingPathComponent("link.png")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        XCTAssertEqual(try ImageRequest.references(in: ["image": link.path]).count, 1)

        let styled: [String: Any] = ["images": [["image": ImageFixtures.pngBase64, "strength": 2] as [String: Any],
                                               ["image": file.path, "strength": 0.25] as [String: Any]]]
        let references = try ImageRequest.references(in: styled)
        XCTAssertEqual(references.map(\.strength), [1, 0.25], "强度夹到 0~1")
        XCTAssertEqual(references[0].data, ImageFixtures.pngData)
    }

    func testUnreadableReferencesAreReportedByPosition() throws {
        let directory = temporaryDirectory()
        let cases: [([String: Any], Int, String)] = [
            (["image": "not base64 !!"], 1, "不是 PNG / JPEG / WebP 图片"),
            (["image": "/nope/missing.png"], 1, "不是文件，或文件不存在"),
            (["image": directory.path], 1, "不是文件，或文件不存在"),
            (["image": "data:image/png;base64,!!!!"], 1, "data URL"),
            (["image": "ftp://x/y.png"], 1, "不是 PNG / JPEG / WebP 图片"),
            (["image": "https://"], 1, "网址格式不对"),
            (["images": [["strength": 0.5] as [String: Any]]], 1, #""image""#),
            (["image": 42 as NSNumber], 1, "要写成字符串"),
            (["images": [ImageFixtures.pngBase64, "   "]], 2, "要写成字符串"),
        ]
        for (json, index, reason) in cases {
            XCTAssertThrowsError(try ImageRequest.references(in: json), "\(json)") { error in
                guard case ImageRequest.ParseError.reference(let position, let detail) = error else { return XCTFail("\(error)") }
                XCTAssertEqual(position, index)
                XCTAssertTrue(detail.contains(reason), "\(error.localizedDescription)")
                XCTAssertTrue(error.localizedDescription.hasPrefix("第 \(index) 张引用图"), error.localizedDescription)
            }
        }
    }

    func testReferencesHaveSizeLimits() throws {
        // 单张：文件头是 PNG，内容随意
        var big = ImageFixtures.pngData
        big.append(Data(repeating: 0, count: ImageReference.byteLimit))
        XCTAssertThrowsError(try ImageRequest.references(in: ["image": big.base64EncodedString()])) { error in
            XCTAssertTrue(error.localizedDescription.contains("单张"), error.localizedDescription)
        }
        let file = temporaryDirectory().appendingPathComponent("big.png")
        try big.write(to: file)
        XCTAssertThrowsError(try ImageRequest.references(in: ["image": file.path]), "读文件之前先看大小，不把大文件读进来")

        // 合计：三张单看都合法，加起来超了
        let chunk = ImageFixtures.pngData + Data(repeating: 0, count: ImageReference.totalByteLimit / 3)
        let tooMuch = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode([chunk.base64EncodedString(), chunk.base64EncodedString(), chunk.base64EncodedString()])) as? [String])
        XCTAssertThrowsError(try ImageRequest.references(in: ["images": tooMuch])) { error in
            guard case ImageRequest.ParseError.referencesTooLarge = error else { return XCTFail("\(error)") }
            XCTAssertTrue(error.localizedDescription.contains("20MB"), error.localizedDescription)
        }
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
