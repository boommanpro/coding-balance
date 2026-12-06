import Foundation

// MARK: - 开源提示词库的解析
//
// 各个来源的文件格式都不一样，这里把它们读成同一种「案例」。只做确定性的文本解析，不调用模型。
// 取回来的内容一律当作不可信的数据：只认标题、代码块、图片地址这几样结构，其余文字不看也不执行。
// 一个来源的格式变了，最坏是这一条解析不出来被跳过，不会把别的来源或应用带坏

/// 从一个来源里读出来的一条案例，还没变成库里的条目
struct ImportedPromptCase {
    /// 这一条的编号，在同一家来源里稳定不变（case12、gpt4o-12、nbpro-3.2）
    var id: String
    var title: String
    var prompt: String
    /// 英文版；有的话和中英文一起存成 [中文] / [English] 两段
    var promptEn: String? = nil
    /// 来源自己的分类；没有分类的来源由关键词归到统一的分类里
    var category: String? = nil
    var credit: String? = nil
    var sourceURL: String? = nil
    /// 输出图的地址，第一张当封面
    var images: [String] = []
    /// 生成时要先给一张参考图
    var needsReference = false
    var tags: [String] = []
    /// 来源标成精选的
    var featured = false
}

/// 一个来源读出来的全部内容
struct ImportedPromptSource {
    var cases: [ImportedPromptCase] = []
    var categories: [ImagePromptCategory] = []
    var templates: [ImagePromptTemplate] = []
}

enum PromptSourceParser {
    enum Failure: Error, LocalizedError {
        case badFormat(String)

        var errorDescription: String? {
            switch self {
            case .badFormat(let what): return "文件格式变了，认不出\(what)"
            }
        }
    }

    // MARK: awesome-gpt-image-2：案例与写法指南都是 JSON

    /// cases 是 data/cases.json，style 是 data/style-library.json；rawBase 是仓库里 raw 文件的根地址
    static func awesome(cases: Data, style: Data, rawBase: String) throws -> ImportedPromptSource {
        guard let library = try? JSONSerialization.jsonObject(with: style) as? [String: Any] else { throw Failure.badFormat("style-library.json") }
        guard let root = try? JSONSerialization.jsonObject(with: cases) as? [String: Any],
              let list = root["cases"] as? [[String: Any]] else { throw Failure.badFormat("cases.json") }

        var byValue: [String: String] = [:]
        var categories: [ImagePromptCategory] = []
        for entry in library["categories"] as? [[String: Any]] ?? [] {
            guard let id = entry["id"] as? String, let value = entry["value"] as? String else { continue }
            byValue[value] = id
            categories.append(ImagePromptCategory(id: id, name: bilingual(entry["title"]) ?? value, source: "awesome"))
        }

        var result = ImportedPromptSource(categories: categories)
        for entry in list {
            guard let prompt = (entry["prompt"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !prompt.isEmpty,
                  let category = (entry["category"] as? String).flatMap({ byValue[$0] }),
                  let id = number(of: entry["id"]) else { continue }
            let image = (entry["image"] as? String).map { rawBase + "/data/images/" + ($0 as NSString).lastPathComponent } ?? ""
            // 标签 = 风格 + 场景，搜索时一并匹配
            var tags = (entry["styles"] as? [String]) ?? []
            for scene in entry["scenes"] as? [String] ?? [] where !tags.contains(scene) { tags.append(scene) }
            result.cases.append(ImportedPromptCase(
                id: "case\(id)",
                title: (entry["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? "案例 \(id)",
                prompt: prompt,
                category: category,
                credit: (entry["sourceLabel"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
                sourceURL: Markdown.url((entry["sourceUrl"] as? String) ?? ""),
                images: image.isEmpty ? [] : [image],
                tags: tags.map { String($0.prefix(40)) },
                featured: entry["featured"] as? Bool ?? false,
            ))
        }

        for entry in library["templates"] as? [[String: Any]] ?? [] {
            guard let id = entry["id"] as? String, let title = bilingual(entry["title"]) else { continue }
            let category = (entry["category"] as? String).flatMap { byValue[$0] } ?? (entry["category"] as? String)
            let examples = (entry["exampleCases"] as? [Any] ?? []).compactMap { number(of: $0) }.map { "case\($0)" }
            let caseIDs = Set(result.cases.map(\.id))
            result.templates.append(ImagePromptTemplate(
                id: id, title: title,
                description: bilingual(entry["description"]),
                category: category,
                tags: (entry["tags"] as? [String] ?? []).compactMap(\.self),
                useWhen: bilingual(entry["useWhen"]),
                guidance: pickList(entry["guidance"]),
                pitfalls: pickList(entry["pitfalls"]),
                exampleCases: examples.filter { caseIDs.contains($0) },
            ))
        }
        return result
    }

    // MARK: awesome-prompts（songtianlun）：一个 JSON 文件，中英文分开存

    /// json 是 docs/data/cases.json；rawBase 是仓库里 docs 目录的 raw 地址
    static func curated(json: Data, rawBase: String) throws -> ImportedPromptSource {
        guard let root = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
              let list = root["cases"] as? [[String: Any]] else { throw Failure.badFormat("cases.json") }

        var result = ImportedPromptSource()
        for entry in root["categories"] as? [[String: Any]] ?? [] {
            guard let id = entry["id"] as? String else { continue }
            var category = ImagePromptCategory(id: "stl-\(id)", name: bilingual(entry["label"]) ?? id)
            category.source = "stl"
            result.categories.append(category)
        }
        for entry in list {
            // 生成视频的不是生图提示词
            if let modality = entry["modality"] as? String, modality.contains("video"), !modality.contains("image") { continue }
            guard let id = entry["id"] as? String, let english = (entry["prompt"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !english.isEmpty else { continue }
            let language = entry["prompt_language"] as? String ?? "en"
            let translations = entry["prompt_translations"] as? [String: String] ?? [:]
            let chinese = language.hasPrefix("zh") ? english : translations["zh"]
            var item = ImportedPromptCase(
                id: "stl-\(id)",
                title: bilingual(entry["title"]) ?? id,
                prompt: chinese ?? english,
                promptEn: language.hasPrefix("zh") ? translations["en"] : english,
                category: "stl-\((entry["category"] as? String) ?? "other")",
            )
            let source = entry["source"] as? [String: Any] ?? [:]
            item.credit = (source["title"] as? String)?.nilIfEmpty ?? (source["author"] as? String)?.nilIfEmpty
            item.sourceURL = Markdown.url((source["url"] as? String) ?? "")
            var outputs: [String] = []
            var inputs: [String] = []
            for image in entry["images"] as? [[String: Any]] ?? [] {
                guard let path = image["src"] as? String else { continue }
                let url = Markdown.url(path.hasPrefix("/") ? rawBase + path : rawBase + "/" + path)
                guard !url.isEmpty else { continue }
                if (image["role"] as? String) == "input" || (image["role"] as? String) == "reference" { inputs.append(url) } else { outputs.append(url) }
            }
            item.images = outputs.isEmpty ? inputs : outputs
            item.needsReference = (entry["requires_reference"] as? Bool) ?? !inputs.isEmpty
            item.tags = (entry["tags"] as? [String] ?? []).map { String($0.prefix(40)) }
            result.cases.append(item)
        }
        return result
    }

    // MARK: README 里逐条列案例的几个库
    //
    // 标题是「### 案例 12：标题 (by [@作者](地址))」这样的样子，正文里有图片地址和一个代码块

    /// Awesome-Nano-Banana-images：中文 README 与英文 README 按编号对上。
    /// 同一个编号在 Nano Banana Pro 与 Nano Banana 两节里各有一个，所以编号前带上是哪一节
    static func nanoBanana(chinese: String, english: String, rawBase: String) throws -> ImportedPromptSource {
        let zh = readmeCases(chinese, rawBase: rawBase, proMarker: "Nano Banana Pro")
        let en = readmeCases(english, rawBase: rawBase, proMarker: "Nano Banana Pro")
        guard !zh.isEmpty else { throw Failure.badFormat("README") }
        var englishByID: [String: ImportedPromptCase] = [:]
        for item in en { englishByID[item.id] = item }
        var result = ImportedPromptSource()
        for var item in zh {
            if let translated = englishByID[item.id] { item.promptEn = translated.prompt }
            result.cases.append(item)
        }
        return result
    }

    /// awesome-gpt4o-images：中文 README 与英文 README 按编号对上
    static func gpt4o(chinese: String, english: String, rawBase: String) throws -> ImportedPromptSource {
        var result = ImportedPromptSource()
        result.cases = readmeCases(chinese, rawBase: rawBase, idPrefix: "gpt4o-")
        guard !result.cases.isEmpty else { throw Failure.badFormat("README") }
        let translated = Dictionary(readmeCases(english, rawBase: rawBase, idPrefix: "gpt4o-").map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for index in result.cases.indices {
            if let other = translated[result.cases[index].id] { result.cases[index].promptEn = other.prompt }
        }
        return result
    }

    /// Awesome-Seedream-Four-Images：一个案例可能有好几个提示词，各配一张输出图，拆成几条
    static func seedream(_ markdown: String, rawBase: String) throws -> ImportedPromptSource {
        var result = ImportedPromptSource()
        for (heading, body) in Markdown.sections(markdown, heading: Patterns.caseHeading) {
            guard let parsed = Markdown.caseHeading(heading, body: body) else { continue }
            let outputs = Markdown.images(body, rawBase: rawBase).filter { !Markdown.looksLikeInput($0) }
            let inputs = Markdown.images(body, rawBase: rawBase).filter(Markdown.looksLikeInput)
            let prompts = Markdown.numberedPrompts(body)
            for (index, prompt) in prompts.enumerated() {
                var item = ImportedPromptCase(
                    id: prompts.count > 1 ? "seedream-\(parsed.number)-\(index + 1)" : "seedream-\(parsed.number)",
                    title: prompts.count > 1 ? "\(parsed.title)（\(index + 1)）" : parsed.title,
                    prompt: prompt,
                    category: nil,
                    credit: parsed.author,
                    sourceURL: parsed.sourceURL,
                )
                // 第几个提示词配第几张输出图；对不上就都用第一张
                item.images = [outputs.indices.contains(index) ? outputs[index] : outputs.first].compactMap { $0 }
                item.needsReference = !inputs.isEmpty
                result.cases.append(item)
            }
        }
        return result
    }

    /// awesome-nanobanana-pro：二级标题是分类，三级标题是「### 3.2. 标题」
    static func nanoPro(_ markdown: String, rawBase: String) throws -> ImportedPromptSource {
        var result = ImportedPromptSource()
        for (group, body) in Markdown.sections(markdown, heading: Patterns.numberedGroup) {
            guard let groupID = Patterns.numberedGroup.first(in: group).map({ $0.group(1) }) else { continue }
            let groupName = group.replacingOccurrences(of: "^#{1,6}\\s*[\\d.]+\\s*", with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespaces)
            if groupName == "Resources" || groupName == "Contributing" || groupName == "Star History" { continue }
            var category = ImagePromptCategory(id: "nbpro-\(groupID)", name: nanoProCategoryNames[groupID] ?? groupName)
            category.source = "nbpro"
            result.categories.append(category)
            for (heading, section) in Markdown.sections(body, heading: Patterns.numberedHeading) {
                guard let match = Patterns.numberedHeading.first(in: heading), let prompt = Markdown.prompt(in: section) else { continue }
                var item = ImportedPromptCase(
                    id: "nbpro-\(match.group(1))",
                    title: heading.replacingOccurrences(of: "^#{1,6}\\s*[\\d.]+\\s*", with: "", options: .regularExpression)
                        .trimmingCharacters(in: .whitespaces),
                    prompt: prompt,
                    category: "nbpro-\(groupID)",
                )
                let source = Markdown.links(section).first { $0.label.hasPrefix("@") || $0.label.lowercased().contains("http") }
                if let source {
                    item.credit = String(source.label.dropFirst(source.label.hasPrefix("@") ? 1 : 0)).nilIfEmpty
                    item.sourceURL = source.url
                }
                item.images = Markdown.images(section, rawBase: rawBase)
                result.cases.append(item)
            }
        }
        return result
    }

    /// awesome-gpt-image-2-API-Prompts：一个 README 里按类别分成几节，每节里「### Case 12: [标题](地址) (by [@作者](地址))」。
    /// 结尾混着几节与案例无关的文字，只认带编号的案例标题
    static func evolink(_ markdown: String, rawBase: String) throws -> ImportedPromptSource {
        var result = ImportedPromptSource()
        var used: Set<String> = []
        for (group, body) in Markdown.sections(markdown, heading: Patterns.group) {
            guard Patterns.caseHeading.first(in: body) != nil else { continue }
            let category = "evolink-" + evolinkCategory(group)
            used.insert(String(category.dropFirst("evolink-".count)))
            for (heading, section) in Markdown.sections(body, heading: Patterns.caseHeading) {
                guard let parsed = Markdown.caseHeading(heading, body: section), let prompt = Markdown.prompt(in: section) else { continue }
                var item = ImportedPromptCase(
                    id: "evolink-\(parsed.number)",
                    title: parsed.title,
                    prompt: prompt,
                    category: category,
                    credit: parsed.author,
                    sourceURL: parsed.sourceURL
                )
                item.images = Markdown.images(section, rawBase: rawBase)
                result.cases.append(item)
            }
        }
        // 用到的分类才列出来
        for (id, name) in evolinkCategoryNames where used.contains(id) {
            result.categories.append(ImagePromptCategory(id: "evolink-\(id)", name: name, source: "evolink"))
        }
        return result
    }

    // MARK: 内部

    /// README 里「### 案例 12：…」「### Example 12: …」「### Case 12: …」这样的案例
    private static func readmeCases(_ markdown: String, rawBase: String, idPrefix: String = "", proMarker: String = "") -> [ImportedPromptCase] {
        var items: [ImportedPromptCase] = []
        var currentPrefix = idPrefix
        for (heading, body) in Markdown.sections(markdown, heading: Patterns.anyHeading) {
            // Nano Banana 的 README 里同一个编号在两节里各有一条：按所在的节区分
            if !proMarker.isEmpty, heading.contains(proMarker), heading.contains("Pro") {
                currentPrefix = idPrefix.isEmpty ? "nbpro-" : idPrefix
            } else if !proMarker.isEmpty, heading.contains("Nano Banana") {
                currentPrefix = idPrefix.isEmpty ? "nb-" : idPrefix
            }
            guard let parsed = Markdown.caseHeading(heading, body: body), let prompt = Markdown.prompt(in: body) else { continue }
            let outputs = Markdown.images(body, rawBase: rawBase).filter { !Markdown.looksLikeInput($0) }
            let inputs = Markdown.images(body, rawBase: rawBase).filter(Markdown.looksLikeInput)
            var item = ImportedPromptCase(
                id: "\(currentPrefix)\(parsed.number)",
                title: parsed.title,
                prompt: prompt,
                credit: parsed.author,
                sourceURL: parsed.sourceURL,
                images: outputs.isEmpty ? inputs : outputs,
            )
            item.needsReference = !inputs.isEmpty || body.contains("需上传参考") || body.contains("需要上传")
            items.append(item)
        }
        // 目录里也照着标题的格式列了一遍：那些没有代码块，上面已经跳过了
        return items
    }

    /// JSON 里的编号可能是数字也可能是字符串
    private static func number(of value: Any?) -> Int? {
        if let value = value as? Int { return value }
        if let value = value as? String { return Int(value) }
        if let number = value as? NSNumber { return number.intValue }
        return nil
    }

    /// 中英对照的字段取中文，只有一种语言时取那一种
    private static func bilingual(_ value: Any?) -> String? {
        if let pair = value as? [String: Any] { return pickText(pair["zh"]) ?? pickText(pair["en"]) }
        return pickText(value)
    }

    private static func pickText(_ value: Any?) -> String? {
        if let text = value as? String { return text.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty }
        if let list = value as? [Any] { return pickList(value).joined(separator: " ").nilIfEmpty }
        return nil
    }

    private static func pickList(_ value: Any?) -> [String] {
        if let pair = value as? [String: Any] { return pickList(pair["zh"]).nilIfEmpty ?? pickList(pair["en"]) }
        guard let list = value as? [Any] else { return [] }
        return list.compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty }
    }

    private static let nanoProCategoryNames: [String: String] = [
        "1": "写实与美学", "2": "创意实验", "3": "教育与知识", "4": "电商与虚拟棚拍", "5": "职场与效率",
        "6": "修图与老照片修复", "7": "室内设计", "8": "社媒与营销", "9": "日常生活与翻译", "10": "社交平台与头像",
    ]

    private static func evolinkCategory(_ heading: String) -> String {
        let lower = heading.lowercased()
        for (key, words) in [("ecommerce", ["e-commerce", "ecommerce"]), ("ad", ["ad creative", "advertising"]), ("portrait", ["portrait", "photography"]),
                             ("poster", ["poster", "illustration"]), ("character", ["character"]), ("ui", ["ui", "social media", "mockup"]),
                             ("community", ["comparison", "community"])] {
            if words.contains(where: lower.contains) { return key }
        }
        return "other"
    }

    private static let evolinkCategoryNames: [(String, String)] = [
        ("ecommerce", "电商与商品图"), ("ad", "广告创意"), ("portrait", "人像与摄影"), ("poster", "海报与插画"),
        ("character", "角色设计"), ("ui", "界面与社媒"), ("community", "对比与社区案例"), ("other", "其他"),
    ]

    private struct Patterns {
        /// 「### 案例 12：…」「### Case 12: …」「### Example 12: …」
        static let caseHeading = Pattern("^#{3,4}\\s*(?:例|案例|Case|Example)\\s*\\d+\\s*[:：].*$")
        static let anyHeading = Pattern("^#{2,4}\\s+.*$")
        /// 二级标题「## 3. 分类名」
        static let group = Pattern("^##\\s+.*$")
        static let numberedGroup = Pattern("^#{2,3}\\s*(\\d+)\\.\\s+.*$")
        /// 三级标题「### 3.2. 标题」
        static let numberedHeading = Pattern("^#{3,4}\\s*(\\d+\\.\\d+)\\.\\s+.*$")
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

private extension Array where Element == String {
    var nilIfEmpty: [String]? { isEmpty ? nil : self }
}

// MARK: - Markdown 的小工具
// 只管这里用得上的几样：标题分节、代码块、链接、图片地址

final class Pattern {
    private let expression: NSRegularExpression

    init(_ pattern: String) {
        expression = try! NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines])
    }

    func all(in text: String) -> [Hit] {
        expression.matches(in: text, range: NSRange(text.startIndex..., in: text)).map { Hit(result: $0, text: text) }
    }

    func first(in text: String) -> Hit? {
        expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)).map { Hit(result: $0, text: text) }
    }

    struct Hit {
        let result: NSTextCheckingResult
        let text: String

        func group(_ index: Int) -> String {
            guard index < result.numberOfRanges, let range = Range(result.range(at: index), in: text) else { return "" }
            return String(text[range])
        }
    }
}

enum Markdown {
    /// 一个标题和它下面的内容：到下一个标题为止。代码块里的 # 不算标题
    static func sections(_ text: String, heading: Pattern) -> [(heading: String, body: String)] {
        var result: [(String, String)] = []
        var current: (String, String)?
        var fenced = false
        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") { fenced.toggle(); if current != nil { current?.1 += line + "\n" }; continue }
            if !fenced, heading.first(in: line) != nil {
                if let current { result.append((current.0, current.1)) }
                current = (line, "")
                continue
            }
            if current != nil { current?.1 += line + "\n" }
        }
        if let current { result.append((current.0, current.1)) }
        return result
    }

    /// 围栏代码块里的内容，首尾的空行去掉
    static func fenced(_ text: String) -> [String] {
        var blocks: [String] = []
        var current: [String]?
        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                if let block = current { blocks.append(block.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)) }
                current = current == nil ? [] : nil
                continue
            }
            current?.append(line)
        }
        return blocks
    }

    /// 正文里的提示词：第一个够长的代码块
    static func prompt(in body: String) -> String? {
        fenced(body).first { $0.count >= 4 }?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    }

    /// 「**提示词1:**」「**提示词2：**」后面的代码块；没有编号就只有一个
    static func numberedPrompts(_ body: String) -> [String] {
        let marker = Pattern("\\*\\*\\s*提示词\\s*\\d+\\s*[:：]\\s*\\*\\*")
        let parts = marker.all(in: body)
        guard !parts.isEmpty else { return prompt(in: body).map { [$0] } ?? [] }
        var result: [String] = []
        for (index, part) in parts.enumerated() {
            guard let from = Range(part.result.range, in: body),
                  let to = index + 1 < parts.count ? Range(parts[index + 1].result.range, in: body)?.lowerBound : body.endIndex else { continue }
            if let piece = prompt(in: String(body[from.upperBound..<to])) { result.append(piece) }
        }
        return result
    }

    struct Link {
        var label: String
        var url: String
    }

    /// [文字](地址)
    static func links(_ text: String) -> [Link] {
        Pattern("\\[([^\\]]*)\\]\\(\\s*([^)）\\s]+)(?:\\s+\"[^\"]*\")?\\s*[)）]")
            .all(in: text)
            .map { Link(label: $0.group(1).trimmingCharacters(in: .whitespaces), url: url($0.group(2))) }
            .filter { !$0.url.isEmpty }
    }

    /// 图片地址：HTML 的 <img src> 与 Markdown 的 ![]()。相对地址按 rawBase 补全，徽章一类的不要
    static func images(_ text: String, rawBase: String) -> [String] {
        var found = Pattern("<img[^>]*\\ssrc\\s*=\\s*[\"']([^\"']+)[\"']").all(in: text).map { $0.group(1) }
        found += Pattern("!\\[[^\\]]*\\]\\(\\s*([^)\\s]+)").all(in: text).map { $0.group(1) }
        var seen: Set<String> = []
        return found.compactMap { source -> String? in
            let resolved = url(source.contains("://") ? source : rawBase + "/" + source)
            guard !resolved.isEmpty, !resolved.lowercased().hasSuffix(".svg"), !resolved.contains("shields.io"),
                  !resolved.contains("badgen"), seen.insert(resolved).inserted else { return nil }
            return resolved
        }
    }

    /// 输入图、改图前的图：地址里带 input、before 的
    static func looksLikeInput(_ source: String) -> Bool {
        let name = (source as NSString).lastPathComponent.lowercased()
        return name.contains("input") || name.contains("before")
    }

    /// 地址里混进来的 Markdown 记号去掉（有的作者把编号写成了粗体）；只放行 http(s)
    static func url(_ raw: String) -> String {
        var value = raw.replacingOccurrences(of: "*", with: "")
        while let last = value.last, ")）.,;".contains(last) { value.removeLast() }
        guard value.lowercased().hasPrefix("https://") || value.lowercased().hasPrefix("http://") else { return "" }
        return value
    }

    struct CaseHeading {
        var number: Int
        var title: String
        var sourceURL: String?
        var author: String?
    }

    /// 「### 案例 12：标题 (by [@作者](地址))」「### Example 12: [标题](地址) (by [作者](地址))」
    static func caseHeading(_ heading: String, body: String = "") -> CaseHeading? {
        let line = heading.replacingOccurrences(of: "^#{1,6}\\s*", with: "", options: .regularExpression).trimmingCharacters(in: .whitespaces)
        guard let match = Pattern("^\\s*(?:例|案例|Case|Example)\\s*(\\d+)\\s*[:：]\\s*(.*)$").first(in: line),
              let number = Int(match.group(1)) else { return nil }
        let rest = match.group(2)
        let split = Pattern("^(.*?)\\s*[（(]\\s*by\\s+(.*)$").first(in: rest)
        let titlePart = split?.group(1) ?? rest
        // 作者部分带着自己那半边括号：先从里面找链接，找不到再当文字
        let authorPart = split?.group(2) ?? ""

        let titleLinks = links(titlePart)
        let title = titleLinks.first?.label.nilIfEmpty ?? titlePart.trimmingCharacters(in: .whitespaces)
        let bodyLinks = links(body)
        let authorLinks = links(authorPart)
        let author = authorLinks.first?.label.replacingOccurrences(of: "^@", with: "", options: .regularExpression).nilIfEmpty
            ?? authorPart.replacingOccurrences(of: "[)）\\s]+$", with: "", options: .regularExpression).nilIfEmpty
        // 标题没带链接的，原帖地址在正文里：「[原文链接](地址)」「[Source](地址)」
        let bodyLink = bodyLinks.first { link in
            let label = link.label.lowercased()
            return label.contains("原文") || label.contains("source") || label.contains("来源") || label.contains("link") || label.contains("post")
        }
        return CaseHeading(number: number, title: title, sourceURL: titleLinks.first?.url ?? bodyLink?.url, author: author)
    }
}
