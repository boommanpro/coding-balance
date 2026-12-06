import Foundation

// MARK: - Venice 适配器
//
// Venice 的生图接口：
//   GET  /models?type=image     模型目录，model_spec.constraints 里是每个模型的尺寸能力
//   GET  /models?type=inpaint   编辑模型目录：哪些模型能带图、最多几张
//   POST /image/generate        文生图。请求体里的 variants、aspect_ratio、resolution、steps 等都是 Venice 自己的字段；
//                               支持风格参考的模型在这里带 style_references
//   POST /image/multi-edit      带引用图：切到同族的编辑模型（生图模型名加 -edit），成功时直接回图片文件
// 这些格式只出现在这个文件里；对外的统一模型见 ImageModels.swift

struct VeniceImageAdapter: ImageProviderAdapter {
    let provider = ProviderKind.venice
    /// 必须显式写成 String?：写成 String 与协议里的可选类型不完全匹配，会被悄悄换成默认的 nil
    let catalogPath: String? = "/models?type=image"
    let extraCatalogPaths: [String] = ["/models?type=inpaint"]

    /// Venice 推荐的默认模型
    static let recommendedModel = "gpt-image-2-5-flare"
    /// params 里允许原样交给 Venice 的键；其余忽略，避免把无效参数发给上游
    static let passthroughKeys: Set<String> = [
        "steps", "cfg_scale", "style_preset", "enhance", "embed", "hide_watermark", "safe_mode",
    ]
    static let editPath = "/image/multi-edit"
    /// 编辑模型的 id：生图模型名加后缀。个别对不上的在这里写死
    static let editSuffix = "-edit"
    static let editAliases = ["kling-v4-text-to-image": "kling-v4-image-edit", "grok-imagine-image": "grok-imagine-edit"]
    /// 编辑模型目录里没写最多能带几张时的上限
    static let defaultEditInputs = 3
    /// 带引用图时由编辑模型承接：它的接口对字段有白名单，随机种子、负面提示词和采样参数一概不传
    static let editOmits = ["seed", "negative_prompt", "steps", "cfg_scale", "style_preset", "hide_watermark"]

    // MARK: 目录

    func modelSpecs(fromCatalog data: Data) -> [ImageModelSpec] {
        modelSpecs(fromCatalog: data, extraCatalogs: [:])
    }

    func modelSpecs(fromCatalog data: Data, extraCatalogs: [String: Data]) -> [ImageModelSpec] {
        guard let items = Self.entries(data) else { return [] }
        // 编辑模型目录拉不到时是空的：主目录照常可用，只是不知道哪些模型能带引用图
        let edits = extraCatalogPaths.compactMap { extraCatalogs[$0] }.last.flatMap(Self.entries) ?? []
        var availableEdits: [String: [String: Any]] = [:]
        for edit in edits where !Self.isOffline(edit) {
            if let id = edit["id"] as? String { availableEdits[id] = edit }
        }
        var seen = Set<String>()
        return items.compactMap { item -> ImageModelSpec? in
            guard var spec = Self.spec(item), seen.insert(spec.model).inserted else { return nil }
            spec.references = Self.referenceCapability(of: item, model: spec.model, edits: availableEdits)
            return spec
        }
    }

    private static func entries(_ data: Data) -> [[String: Any]]? {
        (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["data"] as? [[String: Any]]
    }

    /// 目录条目是否离线。生图目录写在外层，编辑目录写在 model_spec 里
    private static func isOffline(_ item: [String: Any]) -> Bool {
        (item["offline"] as? Bool) == true || (item["model_spec"] as? [String: Any])?["offline"] as? Bool == true
    }

    private static func spec(_ item: [String: Any]) -> ImageModelSpec? {
        guard let id = item["id"] as? String else { return nil }
        let modelSpec = item["model_spec"] as? [String: Any] ?? [:]
        let constraints = modelSpec["constraints"] as? [String: Any] ?? [:]
        let aspects = constraints["aspectRatios"] as? [String] ?? []
        let tiers = constraints["resolutions"] as? [String] ?? []
        let sizing: ImageSizing
        if !tiers.isEmpty {
            sizing = .tiered(aspects: aspects, tiers: tiers,
                             defaultAspect: constraints["defaultAspectRatio"] as? String,
                             defaultTier: constraints["defaultResolution"] as? String)
        } else if !aspects.isEmpty {
            sizing = .aspect(ratios: aspects, defaultRatio: constraints["defaultAspectRatio"] as? String)
        } else {
            // 按像素指定尺寸的模型（SDXL 系）：Venice 允许 256~1280，边长按 divisor 对齐
            let divisor = (constraints["widthHeightDivisor"] as? NSNumber)?.intValue ?? 8
            sizing = .pixel(minSide: 256, maxSide: 1280, divisor: max(1, divisor),
                            defaultWidth: 1024, defaultHeight: 1024)
        }

        // 有采样步数的模型才有 steps 约束
        var steps: ImageStepRange?
        if let range = constraints["steps"] as? [String: Any],
           let maxSteps = (range["max"] as? NSNumber)?.intValue, maxSteps > 0 {
            let fallback = (range["default"] as? NSNumber)?.intValue ?? maxSteps
            steps = ImageStepRange(defaultSteps: min(max(1, fallback), maxSteps), max: min(50, maxSteps))
        }

        // 质量档位：pricing.quality 按档位再按质量层级嵌套，取所有层级。Venice 的目录是明确的：没有就是 []
        var qualities: [String] = []
        if let byTier = (modelSpec["pricing"] as? [String: Any])?["quality"] as? [String: Any] {
            var found = Set<String>()
            for level in byTier.values {
                if let level = level as? [String: Any] { found.formUnion(level.keys) }
            }
            qualities = ["low", "medium", "high"].filter { found.contains($0) }
        }

        return ImageModelSpec(
            provider: .venice,
            model: id,
            name: (modelSpec["name"] as? String) ?? id,
            sizing: sizing,
            qualities: qualities,
            steps: steps,
            passthroughParams: Self.passthroughKeys.sorted(),
            defaultParams: ["hide_watermark": .bool(true)],
            supportsNegativePrompt: true,
            supportsSeed: true,
            maxVariants: 4,
            promptLimit: (constraints["promptCharacterLimit"] as? NSNumber)?.intValue ?? 2000,
            offline: isOffline(item),
            pricing: pricingNote(modelSpec["pricing"] as? [String: Any] ?? [:]),
            traits: modelSpec["traits"] as? [String] ?? [],
            recommended: id == recommendedModel)
    }

    /// 引用图走哪条路：优先切到同族的编辑模型（能带多张、真正按图改），
    /// 没有的话看这家在生图接口上是否支持风格参考，都不行就是明确不支持
    private static func referenceCapability(of item: [String: Any], model: String,
                                            edits: [String: [String: Any]]) -> ImageReferenceCapability {
        let modelSpec = item["model_spec"] as? [String: Any] ?? [:]
        let constraints = modelSpec["constraints"] as? [String: Any] ?? [:]
        // wan-2-7-pro-text-to-image 的编辑模型叫 wan-2-7-pro-edit：先按原名找，再去掉「text-to-image」找一次
        let candidates = [model + editSuffix, model.replacingOccurrences(of: "-text-to-image", with: "") + editSuffix,
                          editAliases[model]].compactMap { $0 }
        if let edit = candidates.first(where: { edits[$0] != nil }), let entry = edits[edit] {
            let editConstraints = (entry["model_spec"] as? [String: Any])?["constraints"] as? [String: Any] ?? [:]
            return ImageReferenceCapability(
                limit: max(1, (editConstraints["maxInputImages"] as? NSNumber)?.intValue ?? defaultEditInputs),
                via: edit,
                autoAspect: (editConstraints["aspectRatios"] as? [String] ?? []).contains("auto"),
                omits: editOmits)
        }
        if modelSpec["supportsStyleReferences"] as? Bool == true {
            return ImageReferenceCapability(
                limit: max(1, (constraints["maxStyleReferences"] as? NSNumber)?.intValue ?? 1),
                strength: constraints["supportsStyleReferenceStrength"] as? Bool == true)
        }
        return ImageReferenceCapability(limit: 0)
    }

    /// 「1K $0.03–0.07 · 2K $0.04–0.15」或「$0.03/张」
    private static func pricingNote(_ pricing: [String: Any]) -> String? {
        func usd(_ entry: Any?) -> Double? { ((entry as? [String: Any])?["usd"] as? NSNumber)?.doubleValue }
        func text(_ value: Double) -> String { String(format: "%.4g", value) }
        if let generation = usd(pricing["generation"]) { return "$\(text(generation))/张" }
        guard let byTier = pricing["resolutions"] as? [String: Any] else { return nil }
        let byQuality = pricing["quality"] as? [String: Any] ?? [:]
        let tiers = ["1K", "1.5K", "2K", "4K"].filter { byTier[$0] != nil }
            + byTier.keys.filter { !["1K", "1.5K", "2K", "4K"].contains($0) }.sorted()
        guard !tiers.isEmpty else { return nil }
        return tiers.map { tier in
            let levels = (byQuality[tier] as? [String: Any])?.values.compactMap { usd($0) }.sorted() ?? []
            if let low = levels.first, let high = levels.last, low != high {
                return "\(tier) $\(text(low))–$\(text(high))"
            }
            return "\(tier) $\(text(usd(byTier[tier]) ?? 0))"
        }.joined(separator: " · ")
    }

    // MARK: 请求

    func upstreamRequest(_ request: ImageRequest, model: ImageModelSpec) throws -> NativeImageRequest {
        guard model.provider == provider else { throw ImageAdapterError.providerMismatch }
        if !request.references.isEmpty {
            // 能不能带、带几张在整理请求时已经按能力校验过；走到这里还不支持，说明是绕过校验直接调适配器
            guard let capability = model.references, capability.isSupported else {
                throw ImageAdapterError.referencesUnsupported(model.ref)
            }
            return try referenceRequest(request, model: model, capability: capability)
        }
        var body = generationBody(request, model: model)
        body["variants"] = min(max(1, request.count), model.maxVariants)
        return NativeImageRequest(path: "/image/generate", body: try JSONSerialization.data(withJSONObject: body))
    }

    /// 文生图的请求体（张数除外）
    private func generationBody(_ request: ImageRequest, model: ImageModelSpec) -> [String: Any] {
        var body: [String: Any] = [
            "model": model.model,
            "prompt": request.prompt,
            "format": request.format ?? "png",
        ]
        switch model.sizing {
        case .tiered(let aspects, let tiers, let defaultAspect, let defaultTier):
            body["aspect_ratio"] = Self.pick(request.aspectRatio, in: aspects) ?? defaultAspect ?? aspects.first
            body["resolution"] = Self.pick(request.resolution, in: tiers) ?? defaultTier ?? tiers.first
        case .aspect(let ratios, let defaultRatio):
            body["aspect_ratio"] = Self.pick(request.aspectRatio, in: ratios) ?? defaultRatio ?? ratios.first
        case .pixel(_, _, let divisor, let defaultWidth, let defaultHeight):
            body["width"] = Self.snap(request.width ?? defaultWidth, divisor: divisor)
            body["height"] = Self.snap(request.height ?? defaultHeight, divisor: divisor)
        case .freeform:
            break
        }
        if let steps = model.steps {
            let wanted = ImageRequest.positiveInt(request.params["steps"])
            body["steps"] = min(max(wanted ?? steps.defaultSteps, 1), steps.max)
        }
        for key in Self.passthroughKeys where key != "steps" {
            if let value = request.params[key] { body[key] = value }
        }
        if body["hide_watermark"] == nil { body["hide_watermark"] = false }
        if body["safe_mode"] == nil { body["safe_mode"] = false }
        if let negative = request.negativePrompt, model.supportsNegativePrompt {
            body["negative_prompt"] = negative
        }
        if let quality = request.quality, model.qualities?.contains(quality) == true {
            body["quality"] = quality
        }
        if let seed = request.seed, model.supportsSeed {
            body["seed"] = min(999_999_999, max(0, seed))
        }
        return body
    }

    /// 带引用图的请求
    private func referenceRequest(_ request: ImageRequest, model: ImageModelSpec,
                                  capability: ImageReferenceCapability) throws -> NativeImageRequest {
        if let edit = capability.via {
            // 多图编辑：第一张是底图，其余是图层或参考。字段有白名单，多一个都会被拒
            var body: [String: Any] = [
                "modelId": edit,
                "prompt": request.prompt,
                "images": request.references.map(ImageReferenceParser.locator),
                "output_format": request.format ?? "png",
            ]
            if let aspect = request.aspectRatio { body["aspect_ratio"] = aspect }
            if let resolution = request.resolution { body["resolution"] = resolution }
            if let quality = request.quality { body["quality"] = quality }
            body["safe_mode"] = request.params["safe_mode"] as? Bool ?? false
            return NativeImageRequest(path: Self.editPath, body: try JSONSerialization.data(withJSONObject: body),
                                      binaryResponse: true)
        }
        // 风格参考：仍在生图接口上，其余参数照常
        var body = generationBody(request, model: model)
        body["variants"] = min(max(1, request.count), model.maxVariants)
        body["style_references"] = request.references.map { reference in
            var entry: [String: Any] = ["image": ImageReferenceParser.locator(reference)]
            if let strength = reference.strength { entry["strength"] = strength }
            return entry
        }
        return NativeImageRequest(path: "/image/generate", body: try JSONSerialization.data(withJSONObject: body))
    }

    // MARK: 响应

    func parseResponse(_ data: Data) throws -> ImageResult {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ImageAdapterError.invalidResponse("不是 JSON 对象")
        }
        let images = (root["images"] as? [Any])?.compactMap { entry -> Data? in
            guard let text = entry as? String else { return nil }
            return Data(base64Encoded: text, options: .ignoreUnknownCharacters)
        } ?? []
        let timing = root["timing"] as? [String: Any]
        return ImageResult(
            images: images,
            format: ImageFormat.detect(images.first ?? Data()) ?? "png",
            seed: (root["request"] as? [String: Any]).flatMap { ($0["seed"] as? NSNumber)?.intValue },
            inferenceMs: (timing?["inferenceDuration"] as? NSNumber)?.intValue)
    }

    // MARK: 内部

    private static func pick(_ value: String?, in allowed: [String]) -> String? {
        guard let value, allowed.contains(value) else { return nil }
        return value
    }

    private static func snap(_ value: Int, divisor: Int) -> Int {
        min(1280, max(256, (value / divisor) * divisor))
    }
}
