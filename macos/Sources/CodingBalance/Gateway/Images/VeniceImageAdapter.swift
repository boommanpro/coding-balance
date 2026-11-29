import Foundation

// MARK: - Venice 适配器
//
// Venice 的生图接口：
//   GET  /models?type=image   模型目录，model_spec.constraints 里是每个模型的尺寸能力
//   POST /image/generate      请求体里的 variants、aspect_ratio、resolution、steps 等都是 Venice 自己的字段
// 这两份格式只出现在这个文件里；对外的统一模型见 ImageModels.swift

struct VeniceImageAdapter: ImageProviderAdapter {
    let provider = ProviderKind.venice
    /// 必须显式写成 String?：写成 String 与协议里的可选类型不完全匹配，会被悄悄换成默认的 nil
    let catalogPath: String? = "/models?type=image"

    /// Venice 推荐的默认模型
    static let recommendedModel = "gpt-image-2-5-flare"
    /// params 里允许原样交给 Venice 的键；其余忽略，避免把无效参数发给上游
    static let passthroughKeys: Set<String> = [
        "steps", "cfg_scale", "style_preset", "enhance", "embed", "hide_watermark", "safe_mode",
    ]

    // MARK: 目录

    func modelSpecs(fromCatalog data: Data) -> [ImageModelSpec] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let items = root["data"] as? [[String: Any]] else { return [] }
        var seen = Set<String>()
        return items.compactMap { item -> ImageModelSpec? in
            guard let spec = Self.spec(item), seen.insert(spec.model).inserted else { return nil }
            return spec
        }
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
            offline: (item["offline"] as? Bool) ?? false,
            pricing: pricingNote(modelSpec["pricing"] as? [String: Any] ?? [:]),
            traits: modelSpec["traits"] as? [String] ?? [],
            recommended: id == recommendedModel)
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

    func upstreamRequest(_ request: ImageRequest, model: ImageModelSpec) throws -> (path: String, body: Data) {
        guard model.provider == provider else { throw ImageAdapterError.providerMismatch }
        var body: [String: Any] = [
            "model": model.model,
            "prompt": request.prompt,
            "format": request.format ?? "png",
            "variants": min(max(1, request.count), model.maxVariants),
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
        return ("/image/generate", try JSONSerialization.data(withJSONObject: body))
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
