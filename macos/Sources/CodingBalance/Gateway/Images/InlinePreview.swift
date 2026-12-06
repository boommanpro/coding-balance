import ImageIO
import UniformTypeIdentifiers

/// MCP 内联回传图片的压缩预览。ZCode 等客户端对单个 image 内容块有 5MB 上限，
/// 2K/4K 的 PNG 原图动辄 9MB+，直接 base64 会被整条工具结果拒掉。
/// 这里在内存里生成一份塞进限额的 JPEG 预览（等比缩到最长边 2048，逐档降质量），
/// 磁盘上的原图不动。
enum InlinePreview {
    /// 客户端上限 5MB；按解码后 3.5MB 控制，留出 base64 膨胀（×4/3）与余量
    static let byteLimit = 3_500_000
    static let maxEdge: Double = 2048

    static func data(_ original: Data, format: String) -> (data: Data, mimeType: String) {
        let mime = ["png": "image/png", "jpeg": "image/jpeg", "webp": "image/webp"][format.lowercased()] ?? "image/png"
        guard original.count > byteLimit else { return (original, mime) }
        guard let source = CGImageSourceCreateWithData(original as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return (original, mime) }
        let longEdge = Double(max(image.width, image.height))
        // 依次尝试：先缩到 2048 长边按质量 0.85 编码，不够就降质量、再缩边
        let attempts: [(scale: Double, quality: Double)] = [
            (1.0, 0.85), (1.0, 0.7), (0.7, 0.7), (0.5, 0.65), (0.35, 0.6),
        ]
        var smallest: Data?
        for attempt in attempts {
            let factor = min(1, maxEdge / longEdge) * attempt.scale
            guard let jpeg = encode(image, factor: factor, quality: attempt.quality) else { continue }
            if smallest == nil || jpeg.count < smallest!.count { smallest = jpeg }
            if jpeg.count <= byteLimit { return (jpeg, "image/jpeg") }
        }
        // 极端情况：最小档仍超限也返回最小的那份，总好过让客户端什么都看不到
        return (smallest ?? original, smallest != nil ? "image/jpeg" : mime)
    }

    private static func encode(_ image: CGImage, factor: Double, quality: Double) -> Data? {
        let width = max(1, Int((Double(image.width) * factor).rounded(.down)))
        let height = max(1, Int((Double(image.height) * factor).rounded(.down)))
        guard let context = CGContext(data: nil, width: width, height: height,
                                      bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let scaled = context.makeImage() else { return nil }
        let mutable = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            mutable, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, scaled,
                                   [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return mutable as Data
    }
}
