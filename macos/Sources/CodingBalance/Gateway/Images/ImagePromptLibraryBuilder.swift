import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - 把各处读来的案例合成一个提示词库
//
// 纯函数：拿上各来源的解析结果，拼成库、算出还缺哪些缩略图。取文件、下载图片在 ImagePromptUpdater 里。
// 规则：
//   · 预设、通用负面词和它们的分类一直跟着应用打包的那份走
//   · 各来源按登记的先后收录；提示词与前面重复的不再收一遍
//   · 已经有缩略图的条目不重新下载（原图地址没变，或者上一次就没有记下地址）
//   · 某个来源这次没取到：沿用上一次导入的条目，不让这一家从库里消失

/// 一个来源的登记：从哪个仓库取、叫什么、什么许可、文件怎么读
struct PromptSourceDefinition: Equatable {
    enum Kind: Equatable {
        case awesome
        case curated
        case nanoBanana
        case gpt4o
        case seedream
        case nanoPro
        case evolink
    }

    var id: String
    var name: String
    var repository: String
    var license: String
    var author: String
    var kind: Kind

    var url: String { "https://github.com/\(repository)" }
    var raw: String { "https://raw.githubusercontent.com/\(repository)/main" }

    /// 要从仓库里取的文件（相对仓库根目录）；第二个起取不到也不算失败
    var files: [String] {
        switch kind {
        case .awesome: return ["data/cases.json", "data/style-library.json"]
        case .curated: return ["docs/data/cases.json"]
        case .nanoBanana, .gpt4o: return ["README.md", "README_en.md"]
        case .seedream, .nanoPro, .evolink: return ["README.md"]
        }
    }

    /// 收录的先后：awesome-gpt-image-2 是最早的来源，id 不带前缀，排在最前
    static let all: [PromptSourceDefinition] = [
        PromptSourceDefinition(id: "awesome", name: "awesome-gpt-image-2", repository: "freestylefly/awesome-gpt-image-2",
                               license: "MIT", author: "freestylefly", kind: .awesome),
        PromptSourceDefinition(id: "stl", name: "awesome-prompts", repository: "songtianlun/awesome-prompts",
                               license: "MIT", author: "songtianlun", kind: .curated),
        PromptSourceDefinition(id: "gpt4o", name: "awesome-gpt4o-images", repository: "jamez-bondos/awesome-gpt4o-images",
                               license: "CC BY 4.0", author: "jamez-bondos", kind: .gpt4o),
        PromptSourceDefinition(id: "nano", name: "Awesome-Nano-Banana-images", repository: "PicoTrex/Awesome-Nano-Banana-images",
                               license: "Apache-2.0", author: "PicoTrex", kind: .nanoBanana),
        PromptSourceDefinition(id: "seedream", name: "Awesome-Seedream-Four-Images", repository: "StevenQi7/Awesome-Seedream-Four-Images",
                               license: "Apache-2.0", author: "StevenQi7", kind: .seedream),
        PromptSourceDefinition(id: "nbpro", name: "awesome-nanobanana-pro", repository: "ZeroLu/awesome-nanobanana-pro",
                               license: "MIT", author: "ZeroLu", kind: .nanoPro),
        PromptSourceDefinition(id: "evolink", name: "awesome-gpt-image-2-API-Prompts", repository: "EvoLinkAI/awesome-gpt-image-2-API-and-Prompts",
                               license: "CC0-1.0", author: "EvoLinkAI", kind: .evolink),
    ]
}

enum ImagePromptLibraryBuilder {
    /// 一个来源这次导入的情况
    struct SourceReport: Codable, Equatable {
        var id: String
        var name: String
        /// 这次没取到（沿用上一次的条目）
        var failed = false
        var count = 0
        var added = 0
        var updated = 0
        /// 与前面的来源重复、没有收录的条数
        var duplicates = 0
        var note: String? = nil
    }

    /// 合成的中间结果：库拼好了，缩略图还没下载
    struct Plan {
        var library: ImagePromptLibrary
        var reports: [SourceReport]
        /// 还要下载的缩略图：条目的 id 与它的原图地址
        var downloads: [(id: String, url: String)]
    }

    /// 应用里导入的缩略图、取回来的原图的站内路径
    static let thumbsPrefix = "/library/thumbs/"
    static let originalsPrefix = "/library/originals/"

    /// 取各来源的文件并解析
    static func parse(_ definition: PromptSourceDefinition, files: [Data], rawBase: String = "") throws -> ImportedPromptSource {
        let base = rawBase.isEmpty ? definition.raw : rawBase
        func text(_ index: Int) -> String { index < files.count ? String(decoding: files[index], as: UTF8.self) : "" }
        switch definition.kind {
        case .awesome:
            guard files.count >= 2 else { throw PromptSourceParser.Failure.badFormat("data/cases.json") }
            return try PromptSourceParser.awesome(cases: files[0], style: files[1], rawBase: base)
        case .curated:
            guard let json = files.first else { throw PromptSourceParser.Failure.badFormat("docs/data/cases.json") }
            return try PromptSourceParser.curated(json: json, rawBase: base + "/docs")
        case .nanoBanana: return try PromptSourceParser.nanoBanana(chinese: text(0), english: text(1), rawBase: base)
        case .gpt4o: return try PromptSourceParser.gpt4o(chinese: text(0), english: text(1), rawBase: base)
        case .seedream: return try PromptSourceParser.seedream(text(0), rawBase: base)
        case .nanoPro: return try PromptSourceParser.nanoPro(text(0), rawBase: base)
        case .evolink: return try PromptSourceParser.evolink(text(0), rawBase: base)
        }
    }

    /// 拼出一个新库，并列出还要下载的缩略图。
    /// previous 是应用里上一次导入的（没有就是 nil）；上一次实际在用的是 previous 与 bundled 里新的那一个
    static func plan(previous: ImagePromptLibrary?, bundled: ImagePromptLibrary, thumbsDirectory: URL,
                     results: [(definition: PromptSourceDefinition, result: Result<ImportedPromptSource, Error>)]) -> Plan {
        let active = newer(previous, bundled)
        let presetCategories = bundled.categories.filter { $0.source == nil }
        let presetItems = bundled.items.filter { ($0.source ?? "builtin") == "builtin" }

        var categories: [ImagePromptCategory] = []
        var templates: [ImagePromptTemplate] = []
        var items: [ImagePrompt] = []
        var sources: [ImagePromptSource] = []
        var reports: [SourceReport] = []
        var downloads: [(id: String, url: String)] = []
        var seenKeys: Set<String> = []

        for (definition, result) in results {
            var report = SourceReport(id: definition.id, name: definition.name)
            sources.append(ImagePromptSource(id: definition.id, name: definition.name, url: definition.url,
                                             license: definition.license, author: definition.author))
            let kept = active.items.filter { $0.source == definition.id }
            switch result {
            case .failure(let error):
                // 沿用上一次的：这一家的条目、分类、写法指南都原样留着
                report.failed = true
                report.note = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                report.count = kept.count
                items += kept
                let keptCategories = active.categories.filter { $0.source == definition.id }
                categories += keptCategories
                let categoryIDs = Set(keptCategories.map(\.id))
                templates += active.templates.filter { $0.category.map(categoryIDs.contains) ?? false }

            case .success(let imported):
                categories += imported.categories
                templates += imported.templates
                for item in imported.cases {
                    let prompt = composePrompt(item)
                    guard seenKeys.insert(dedupeKey(prompt)).inserted else {
                        report.duplicates += 1
                        continue
                    }
                    var entry = ImagePrompt(id: item.id, category: item.category ?? guessCategory(item), title: String(item.title.prefix(120)), prompt: prompt)
                    let old = active.items.first { $0.id == entry.id }
                    entry.source = definition.id
                    entry.original = item.images.first
                    entry.credit = item.credit.map { String($0.prefix(60)) }
                    entry.sourceURL = item.sourceURL
                    entry.tags = item.tags.filter { $0.count <= 40 } + (item.needsReference ? ["需要参考图"] : [])
                    entry.featured = item.featured || (old?.featured ?? false)
                    entry.image = thumbPlan(for: entry, previous: old, thumbsDirectory: thumbsDirectory, downloads: &downloads)
                    report.count += 1
                    if kept.contains(where: { $0.id == entry.id }) { report.updated += 1 } else { report.added += 1 }
                    items.append(entry)
                }
            }
            reports.append(report)
        }

        var library = ImagePromptLibrary()
        library.categories = categories + presetCategories
        library.negativeCommon = bundled.negativeCommon
        library.sources = [ImagePromptSource(id: "builtin", name: "精选预设", url: "", license: "", author: "Coding Balance")] + sources
        library.templates = templates
        library.items = items + presetItems
        return Plan(library: library, reports: reports, downloads: downloads)
    }

    /// 缩略图下载完：下载失败的那几条去掉预览图（列表里不留破图），算上时间与摘要
    static func finish(_ plan: Plan, thumbsDirectory: URL, now: Date = Date()) -> (library: ImagePromptLibrary, added: Int, updated: Int) {
        var library = plan.library
        for index in library.items.indices {
            guard let image = library.items[index].image, image.hasPrefix(thumbsPrefix) else { continue }
            let file = thumbsDirectory.appendingPathComponent((image as NSString).lastPathComponent)
            if !FileManager.default.fileExists(atPath: file.path) { library.items[index].image = nil }
        }
        library.importedAt = ISO8601DateFormatter().string(from: now)
        library.digest = library.computedDigest()
        return (library, plan.reports.reduce(0) { $0 + $1.added }, plan.reports.reduce(0) { $0 + $1.updated })
    }

    /// 两份库里新的那一份：导入时间晚的；时间一样或者都没有时用随应用打包的
    static func newer(_ imported: ImagePromptLibrary?, _ bundled: ImagePromptLibrary) -> ImagePromptLibrary {
        guard let imported, (imported.importedAt ?? "") > (bundled.importedAt ?? "") else { return bundled }
        return imported
    }

    // MARK: 内部

    /// 有中英文两版的写成 [中文] / [English] 两段，工作台里可以只留一种语言
    static func composePrompt(_ item: ImportedPromptCase) -> String {
        let prompt = item.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if let english = item.promptEn?.trimmingCharacters(in: .whitespacesAndNewlines), english.count >= 8, english != prompt {
            return String("[中文]\n\(prompt)\n\n[English]\n\(english)".prefix(20_000))
        }
        return String(prompt.prefix(20_000))
    }

    /// 判断是不是同一条提示词：去掉大小写、空白与标点后全文相同。中文也算字符，只有中文的提示词不会都挤成一个
    static func dedupeKey(_ prompt: String) -> String {
        String(String.UnicodeScalarView(prompt.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }))
    }

    /// 缩略图从哪来：上一次就有、原图没换的沿用；已经下载过的直接用；其余的排进下载清单
    private static func thumbPlan(for entry: ImagePrompt, previous: ImagePrompt?, thumbsDirectory: URL,
                                  downloads: inout [(id: String, url: String)]) -> String? {
        guard let url = entry.original, !url.isEmpty else { return nil }
        let path = thumbsPrefix + entry.id + ".jpg"
        if let old = previous, let image = old.image, old.original == nil || old.original == url {
            // 上一次是应用里导入的，文件要还在；随应用打包的（/thumbs/ 下）一直在
            if !image.hasPrefix(thumbsPrefix) || FileManager.default.fileExists(atPath: thumbsDirectory.appendingPathComponent(entry.id + ".jpg").path) {
                return image
            }
        }
        if FileManager.default.fileExists(atPath: thumbsDirectory.appendingPathComponent(entry.id + ".jpg").path) { return path }
        downloads.append((entry.id, url))
        return path
    }

    /// 来源自己没有分类的（几个按案例编号列的 README）：按标题与提示词里的用词，归到最接近的那一类
    static func guessCategory(_ item: ImportedPromptCase) -> String {
        let title = item.title.lowercased()
        let body = title + "\n" + item.prompt.prefix(400).lowercased() + "\n" + (item.promptEn ?? "").prefix(400).lowercased()
        var best = ("cat-other", 0)
        for (category, keywords) in categoryKeywords {
            var score = 0
            for keyword in keywords where body.contains(keyword) { score += title.contains(keyword) ? 3 : 1 }
            if score > best.1 { best = (category, score) }
        }
        return best.0
    }

    private static let categoryKeywords: [(String, [String])] = [
        ("cat-ui", ["ui", "界面", "截图", "screenshot", "dashboard", "仪表盘", "app ", "网页", "website", "web page", "mockup", "后台", "直播",
                    "h5", "login", "登录页"]),
        ("cat-infographic", ["信息图", "infographic", "图表", "chart", "流程图", "flowchart", "图解", "diagram", "思维导图", "mind map",
                             "时间线", "timeline", "ppt", "幻灯片", "slide", "教学卡片", "知识卡片", "cheat sheet", "流程", "步骤图"]),
        ("cat-brand", ["logo", "标志", "品牌", "brand", "vi设计", "vi 设计", "徽章", "badge", "印章", "stamp", "贴纸", "sticker", "表情包",
                       "emoji", "图标", "icon"]),
        ("cat-product", ["商品", "product", "电商", "e-commerce", "ecommerce", "购物", "shopping", "货品", "包装", "packaging", "食品", "food",
                         "菜单", "menu", "广告", "advertis", "手办", "figurine"]),
        ("cat-poster", ["海报", "poster", "封面", "cover", "排版", "typography", "传单", "flyer", "banner", "横幅", "邀请函", "invitation",
                        "菜单卡", "贺卡", "卡片", "card"]),
        ("cat-architecture", ["建筑", "architecture", "室内", "interior", "房间", "room", "空间", "house", "房子", "家具", "furniture",
                              "(floor plan", "户型"]),
        ("cat-history", ["古风", "历史", "history", "朝代", "唐代", "宋代", "汉朝", "中式", "水墨", "浮世绘", "ukiyo", "传统", "vintage",
                         "复古", "retro", "年代", "1900s", "1980s", "1970s", "老照片"]),
        ("cat-document", ["文档", "document", "杂志", "magazine", "报纸", "newspaper", "小报", "newsletter", "简历", "resume", "报告", "书封",
                          "book", "笔记本", "手帐", "worksheet", "识字"]),
        ("cat-character", ["角色", "character", "人偶", "玩偶", "doll", "动漫", "anime", "漫画", "comic", "cosplay", "公仔", "q版", "chibi",
                           "手办化", "黏土", "clay", "3d人物"]),
        ("cat-photo", ["摄影", "photograph", "photo", "写真", "肖像", "portrait", "自拍", "selfie", "头像", "headshot", "人像", "realistic",
                       "写实", "街拍", "胶片", "film photo"]),
        ("cat-illustration", ["插画", "illustration", "水彩", "watercolor", "油画", "painting", "涂鸦", "doodle", "手绘", "线稿", "sketch",
                              "像素", "pixel", "卡通", "cartoon", "风格", "style", "贴纸风", "扁平", "flat"]),
        ("cat-scene", ["场景", "scene", "电影", "cinematic", "镜头", "shot", "分镜", "storyboard", "科幻", "sci-fi", "scifi", "赛博", "cyberpunk",
                       "奇幻", "fantasy", "地图", "map"]),
        ("cat-other", []),
    ]
}

// MARK: - 缩略图

enum ImagePromptThumbnails {
    /// 缩略图长边
    static let edge = 384
    /// 单边与总像素的上限：再大的图不当图片读，免得占满内存
    static let maxSide = 20_000
    static let maxPixels = 80_000_000

    /// 把一张图缩成长边不超过 edge 的 JPEG，透明的地方垫白。读不出来、太大时返回 nil
    static func make(from data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= maxSide, height <= maxSide, width <= maxPixels / height else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: edge,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard let flattened = context.makeImage() else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, flattened, [kCGImageDestinationLossyCompressionQuality: 0.72] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }

    /// 图片的像素尺寸；不是图片时为 nil
    static func size(of data: Data) -> (width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else { return nil }
        return (width, height)
    }

    /// 磁盘上一张图的像素尺寸；不是图片或读不出来时为 nil。只读文件头，不把整张图读进内存
    static func size(at url: URL) -> (width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else { return nil }
        return (width, height)
    }

    /// 图片是什么格式：jpg、png、webp 之一；别的不收
    static func fileExtension(of data: Data) -> String? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let identifier = CGImageSourceGetType(source) as String?,
              let type = UTType(identifier), let ext = type.preferredFilenameExtension?.lowercased() else { return nil }
        return ["jpg", "jpeg", "png", "webp"].contains(ext) ? (ext == "jpeg" ? "jpg" : ext) : nil
    }
}
