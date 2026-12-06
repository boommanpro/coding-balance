import Foundation

// MARK: - OpenAI Images 形状的适配器
//
// 统一模型本来就以 OpenAI Images 为形状，所以这个适配器基本是原样进出：
//   POST /images/generations   请求体 { model, prompt, n, size, quality, response_format, … }
//   POST /images/edits         带引用图时：multipart 表单，image 是底图，image[] 是其余的参考图
//   响应 { data: [{ b64_json | url }] }
// 图片接口与 OpenAI 兼容的供应商都可以直接用它。模型能力未知时按「不约束」处理：
// 尺寸原样传、没有质量档位、不支持负面提示词与种子，由上游自己校验。

struct OpenAIImagesAdapter: ImageProviderAdapter {
    let provider: ProviderKind

    init(provider: ProviderKind) {
        self.provider = provider
    }

    /// 这家没有图片目录接口：用应用自己的模型目录里模态为图像的
    func modelSpecs(fromModels models: [ModelInfo]) -> [ImageModelSpec] {
        var seen = Set<String>()
        return models.filter { $0.modality == .image && seen.insert($0.name).inserted }.map { info in
            ImageModelSpec(provider: provider, model: info.name, name: info.name, sizing: .freeform,
                           supportsNegativePrompt: false, supportsSeed: false, maxVariants: 4,
                           promptLimit: 32_000, pricing: info.priceExtra)
        }
    }

    func upstreamRequest(_ request: ImageRequest, model: ImageModelSpec) throws -> NativeImageRequest {
        guard model.provider == provider else { throw ImageAdapterError.providerMismatch }
        if !request.references.isEmpty { return try editRequest(request, model: model) }
        // 默认要内联内容：地址形式的图片还得再下载一次，且会过期
        var body: [String: Any] = [
            "model": model.model,
            "prompt": request.prompt,
            "n": min(max(1, request.count), model.maxVariants),
            "response_format": "b64_json",
        ]
        if let width = request.width, let height = request.height {
            body["size"] = "\(width)x\(height)"
        }
        if let quality = request.quality, model.qualities?.contains(quality) ?? true {
            body["quality"] = quality
        }
        if let format = request.format { body["output_format"] = format }
        if let negative = request.negativePrompt, model.supportsNegativePrompt { body["negative_prompt"] = negative }
        for (key, value) in request.params where !["model", "prompt"].contains(key) {
            body[key] = value
        }
        return NativeImageRequest(path: "/images/generations", body: try JSONSerialization.data(withJSONObject: body))
    }

    func parseResponse(_ data: Data) throws -> ImageResult {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entries = root["data"] as? [[String: Any]] else {
            throw ImageAdapterError.invalidResponse("缺少 data 数组")
        }
        var images: [Data] = []
        var urls: [URL] = []
        var format = "png"
        for entry in entries {
            if let text = entry["b64_json"] as? String, let decoded = Data(base64Encoded: text, options: .ignoreUnknownCharacters) {
                if images.isEmpty, let detected = ImageFormat.detect(decoded) { format = detected }
                images.append(decoded)
            } else if let text = entry["url"] as? String, let url = URL(string: text) {
                urls.append(url)
            }
        }
        return ImageResult(images: images, format: format, remoteURLs: urls)
    }

    // MARK: 内部

    /// 带引用图：OpenAI 的图片编辑接口是 multipart 表单，只收得了文件内容。
    /// 这家没有声明能带几张，带几张都交给上游校验
    private func editRequest(_ request: ImageRequest, model: ImageModelSpec) throws -> NativeImageRequest {
        if request.references.contains(where: { $0.data == nil }) { throw ImageAdapterError.urlReferencesUnsupported }
        let boundary = "codingbalance-" + UUID().uuidString
        var body = Data()
        func field(_ name: String, _ value: String) {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        field("model", model.model)
        field("prompt", request.prompt)
        field("n", String(min(max(1, request.count), model.maxVariants)))
        if let width = request.width, let height = request.height { field("size", "\(width)x\(height)") }
        if let quality = request.quality, model.qualities?.contains(quality) ?? true { field("quality", quality) }
        if let format = request.format { field("output_format", format) }
        for (index, reference) in request.references.enumerated() {
            let format = reference.format ?? "png"
            let type = ["png": "image/png", "jpeg": "image/jpeg", "webp": "image/webp"][format] ?? "application/octet-stream"
            let name = index == 0 ? "image" : "image[]"
            let header = "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"; "
                + "filename=\"reference-\(index + 1).\(ImageFormat.fileExtension(format))\"\r\n"
                + "Content-Type: \(type)\r\n\r\n"
            body.append(Data(header.utf8))
            body.append(reference.data ?? Data())
            body.append(Data("\r\n".utf8))
        }
        body.append(Data("--\(boundary)--\r\n".utf8))
        return NativeImageRequest(path: "/images/edits", body: body,
                                  contentType: "multipart/form-data; boundary=\(boundary)")
    }
}
