import CryptoKit
import Foundation

// MARK: - 提示词库
//
// 随工作台静态页打包的 prompts.json：精选预设、awesome-gpt-image-2 的案例、每一类画面的写法模板。
// 用户自己添加与收藏的由 ImageService 叠在上面。网页工作台、HTTP 接口与 MCP 都只认这里的类型。

/// 提示词库里的一条
struct ImagePrompt: Codable, Identifiable, Equatable {
    var id: String
    var category: String
    var title: String
    var prompt: String
    var negative: String? = nil
    var tags: [String] = []
    /// 来自哪家：案例库的是 awesome；没写的是应用自带的预设，用户自己加的是 custom
    var source: String? = nil
    /// 预览图（缩略图）的站内路径：随应用打包的案例在 /thumbs/ 下，应用里导入的在 /library/thumbs/ 下
    var image: String? = nil
    /// 原图的地址。看大图时由网关取回来缓存，取不到就看缩略图
    var original: String? = nil
    /// 案例的作者署名与原帖地址
    var credit: String? = nil
    var sourceURL: String? = nil
    var featured: Bool = false

    init(id: String, category: String, title: String, prompt: String, negative: String? = nil, tags: [String] = []) {
        self.id = id
        self.category = category
        self.title = title
        self.prompt = prompt
        self.negative = negative
        self.tags = tags
    }

    private enum CodingKeys: String, CodingKey { case id, category, title, prompt, negative, tags, source, image, original, credit, sourceURL, featured }

    // 文件里除 id、category、title、prompt 外都可能缺省
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        category = try container.decode(String.self, forKey: .category)
        title = try container.decode(String.self, forKey: .title)
        prompt = try container.decode(String.self, forKey: .prompt)
        negative = try container.decodeIfPresent(String.self, forKey: .negative)
        tags = try container.decodeIfPresent([String].self, forKey: .tags) ?? []
        source = try container.decodeIfPresent(String.self, forKey: .source)
        image = try container.decodeIfPresent(String.self, forKey: .image)
        original = try container.decodeIfPresent(String.self, forKey: .original)
        credit = try container.decodeIfPresent(String.self, forKey: .credit)
        sourceURL = try container.decodeIfPresent(String.self, forKey: .sourceURL)
        featured = try container.decodeIfPresent(Bool.self, forKey: .featured) ?? false
    }
}

struct ImagePromptCategory: Codable, Equatable {
    var id: String
    var name: String
    /// 这一组分类来自哪家
    var source: String? = nil
}

/// 提示词库的一处来源
struct ImagePromptSource: Codable, Equatable {
    var id: String
    var name: String
    var url: String? = nil
    var license: String? = nil
    var author: String? = nil
}

/// 一类画面的写法指南：什么时候用、要点、常见的坑
struct ImagePromptTemplate: Codable, Identifiable, Equatable {
    var id: String
    var title: String
    var description: String? = nil
    /// 所属分类的 id
    var category: String? = nil
    var tags: [String] = []
    var useWhen: String? = nil
    var guidance: [String] = []
    var pitfalls: [String] = []
    /// 可以当作范例的案例 id
    var exampleCases: [String] = []
}

/// 随应用打包的提示词库
struct ImagePromptLibrary: Codable, Equatable {
    var categories: [ImagePromptCategory] = []
    var negativeCommon: String = ""
    var items: [ImagePrompt] = []
    var sources: [ImagePromptSource] = []
    var templates: [ImagePromptTemplate] = []
    /// 内容摘要。缩略图的地址按它带版本号，数据更新后浏览器不会继续用旧图
    var digest: String? = nil
    /// 这一份是什么时候从各处导入的（ISO 8601）。应用里导入的与随应用打包的比一比，新的那份生效
    var importedAt: String? = nil

    init(categories: [ImagePromptCategory] = [], negativeCommon: String = "", items: [ImagePrompt] = [],
         sources: [ImagePromptSource] = [], templates: [ImagePromptTemplate] = [], digest: String? = nil, importedAt: String? = nil) {
        self.categories = categories
        self.negativeCommon = negativeCommon
        self.items = items
        self.sources = sources
        self.templates = templates
        self.digest = digest
        self.importedAt = importedAt
    }

    private enum CodingKeys: String, CodingKey { case categories, negativeCommon, items, sources, templates, digest, importedAt }

    /// 按内容算出的摘要：去掉 digest 后按固定顺序编码，取前 12 位十六进制
    func computedDigest() -> String {
        var copy = self
        copy.digest = nil
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let body = (try? encoder.encode(copy)) ?? Data()
        return SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined().prefix(12).lowercased()
    }

    // 早期版本的文件只有分类、通用负面词与条目
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        categories = try container.decodeIfPresent([ImagePromptCategory].self, forKey: .categories) ?? []
        negativeCommon = try container.decodeIfPresent(String.self, forKey: .negativeCommon) ?? ""
        items = try container.decodeIfPresent([ImagePrompt].self, forKey: .items) ?? []
        sources = try container.decodeIfPresent([ImagePromptSource].self, forKey: .sources) ?? []
        templates = try container.decodeIfPresent([ImagePromptTemplate].self, forKey: .templates) ?? []
        digest = try container.decodeIfPresent(String.self, forKey: .digest)
        importedAt = try container.decodeIfPresent(String.self, forKey: .importedAt)
    }
}

/// 提示词库的检索、「相似提示词」与写法指南匹配。都是纯函数，HTTP 接口与 MCP 共用
enum ImagePromptSearch {
    struct Query: Equatable {
        /// 关键词，空格分开，每个词都要命中；中英文都可以
        var text = ""
        var category: String? = nil
        var source: String? = nil
        var favoritesOnly = false
        var limit = 20
    }

    struct Hit: Equatable {
        var item: ImagePrompt
        var score: Double
        /// 正文开头，或命中位置附近的一段
        var snippet: String
    }

    static let maxLimit = 50
    /// 相似提示词默认给的条数
    static let similarLimit = 8

    /// 按关键词、分类、来源、收藏筛出提示词，相关的排在前面。没有关键词时保持库里的顺序
    static func search(_ items: [ImagePrompt], library: ImagePromptLibrary,
                       favorites: Set<String> = [], query: Query) -> [Hit] {
        let tokens = Self.tokens(query.text)
        let names = Dictionary(uniqueKeysWithValues: library.categories.map { ($0.id, $0.name) })
        var hits: [(index: Int, hit: Hit)] = []
        for (index, item) in items.enumerated() {
            if let category = query.category, item.category != category { continue }
            if let source = query.source, (item.source ?? "builtin") != source { continue }
            if query.favoritesOnly && !favorites.contains(item.id) { continue }
            var score = 0.0
            var context: String?
            for token in tokens {
                // 标题最重，其次标签与分类名；正文最轻，而且越靠前越相关
                if item.title.range(of: token, options: compare) != nil {
                    score += 10
                } else if item.tags.contains(where: { $0.range(of: token, options: compare) != nil })
                    || names[item.category]?.range(of: token, options: compare) != nil {
                    score += 6
                } else if item.credit?.range(of: token, options: compare) != nil {
                    score += 4
                } else if let range = item.prompt.range(of: token, options: compare) {
                    let position = item.prompt.distance(from: item.prompt.startIndex, to: range.lowerBound)
                    score += max(1, 4 - Double(position) / 300)
                    context = context ?? snippet(item.prompt, around: range)
                } else {
                    // 有一个词没命中就不算
                    score = 0
                    break
                }
            }
            guard score > 0 || tokens.isEmpty else { continue }
            if item.featured { score += 0.5 }
            hits.append((index, Hit(item: item, score: score, snippet: context ?? snippet(item.prompt, around: nil))))
        }
        if !tokens.isEmpty {
            hits.sort { $0.hit.score != $1.hit.score ? $0.hit.score > $1.hit.score : $0.index < $1.index }
        }
        return hits.prefix(min(max(1, query.limit), maxLimit)).map(\.hit)
    }

    /// 相似的提示词：同一分类优先，其次看正文用词与标题的重合。用于在一条提示词的基础上找可借鉴的写法
    static func similar(_ item: ImagePrompt, in items: [ImagePrompt], limit: Int = similarLimit) -> [ImagePrompt] {
        let words = Self.words(item.prompt)
        let title = Self.words(item.title)
        let tags = Set(item.tags)
        var scored: [(index: Int, item: ImagePrompt, score: Double)] = []
        for (index, other) in items.enumerated() {
            guard other.id != item.id else { continue }
            var score = 0.0
            if other.category == item.category { score += 5 }
            score += Double(min(3, tags.intersection(other.tags).count)) * 0.4
            score += overlap(words, Self.words(other.prompt)) * 8
            score += overlap(title, Self.words(other.title)) * 3
            if score > 0 { scored.append((index, other, score)) }
        }
        let ordered = scored.sorted { lhs, rhs in
            lhs.score != rhs.score ? lhs.score > rhs.score : lhs.index < rhs.index
        }
        return ordered.prefix(max(1, limit)).map(\.item)
    }

    /// 这条提示词所属分类的写法指南；同分类有多个时，标签重合多的排在前面
    static func templates(for item: ImagePrompt, in library: ImagePromptLibrary) -> [ImagePromptTemplate] {
        let tags = Set(item.tags)
        return library.templates
            .filter { $0.category == item.category }
            .sorted { tags.intersection($0.tags).count > tags.intersection($1.tags).count }
    }

    // MARK: 内部

    private static let compare: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
    private static let separators = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters).union(.symbols)
    /// 英文里到处都是的词，算相似度时不算数
    private static let stopwords: Set<String> = [
        "the", "and", "with", "that", "this", "from", "into", "for", "are", "not", "its", "have", "each",
        "should", "must", "also", "when", "than", "them", "they", "then", "these", "those", "will", "your",
    ]

    /// 搜索关键词：按空白与标点切开，不分大小写。没有空格的中文整句算一个词，按子串匹配
    private static func tokens(_ text: String) -> [String] {
        text.lowercased().components(separatedBy: separators).filter { !$0.isEmpty }
    }

    /// 一段文字里的实词：英文取长度不小于 4 的词，中文取相邻的两个字（长卷、水墨、排版……）
    private static func words(_ text: String) -> Set<String> {
        var result = Set<String>()
        var latin = ""
        var han = ""
        func flush() {
            if latin.count >= 4, !stopwords.contains(latin) { result.insert(latin) }
            if han.count > 1 {
                for index in han.indices.dropLast() { result.insert(String(han[index..<han.index(after: index)])) }
            }
            latin = ""
            han = ""
        }
        for character in text.lowercased() {
            if character.isLetter, character.unicodeScalars.allSatisfy({ $0.properties.isIdeographic }) {
                han.append(character)
            } else if !han.isEmpty {
                flush()
                if character.isLetter { latin.append(character) }
            } else if character.isLetter {
                latin.append(character)
            } else {
                flush()
            }
        }
        flush()
        return result
    }

    /// 两个集合的重合程度：重合的个数除以较小的那个的大小
    private static func overlap(_ lhs: Set<String>, _ rhs: Set<String>) -> Double {
        guard !lhs.isEmpty, !rhs.isEmpty else { return 0 }
        return Double(lhs.intersection(rhs).count) / Double(min(lhs.count, rhs.count))
    }

    /// 命中位置附近的一段：前后各留一点上下文，换行压成空格，不把词截成两半
    static func snippet(_ prompt: String, around range: Range<String.Index>?) -> String {
        let match = range ?? prompt.startIndex..<prompt.startIndex
        let start = prompt.index(match.lowerBound, offsetBy: -50, limitedBy: prompt.startIndex) ?? prompt.startIndex
        var end = prompt.index(match.upperBound, offsetBy: 150, limitedBy: prompt.endIndex) ?? prompt.endIndex
        while end > match.upperBound, end < prompt.endIndex, prompt[end].isLetter { end = prompt.index(before: end) }
        let body = prompt[start..<end].split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return (start == prompt.startIndex ? "" : "…") + body + (end == prompt.endIndex ? "" : "…")
    }
}
