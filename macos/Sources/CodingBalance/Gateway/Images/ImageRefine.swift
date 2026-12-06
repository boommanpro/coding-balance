import Foundation

// MARK: - 提示词的二次优化
//
// 把一条提示词交给对话模型，按用户选的方向产出一条新提示词：纯文本到文本，不涉及图片。
// 最常用的方向是「套用风格，嵌入指定内容」：把提示词库里的一条案例当作风格与结构的模板，画面内容换成自己指定的。
// 这里只有与供应商无关的部分：用哪些模型、有哪些方向、请求怎么组、结果怎么取出来。
// 发请求的是 GatewayEngine+Chat.swift

enum PromptRefine {
    /// 用来改写的对话模型，按优先级排：账户里第一个可用的就是默认模型
    static let models = ["deepseek-v4-1-flash-1017", "claude-opus-5-5"]

    struct Direction: Equatable {
        let id: String
        /// 界面上的名字
        let name: String
        /// 一句话说明，界面上的提示
        let hint: String
        /// 给模型的改写要求
        let instructions: String
        let temperature: Double
        /// note 在这个方向里是什么：补充要求、指定内容，还是优化要求
        let noteLabel: String
        let noteRequired: Bool
        let noteLimit: Int

        init(id: String, name: String, hint: String, instructions: String, temperature: Double,
             noteLabel: String = "补充要求", noteRequired: Bool = false, noteLimit: Int = 500) {
            self.id = id
            self.name = name
            self.hint = hint
            self.instructions = instructions
            self.temperature = temperature
            self.noteLabel = noteLabel
            self.noteRequired = noteRequired
            self.noteLimit = noteLimit
        }
    }

    /// 套用风格：把参考提示词当作模板，画面内容换成指定内容
    static let embed = "embed"
    /// 自定义方向：改写要求由调用方在 note 里给出
    static let custom = "custom"

    /// 参考提示词的长度上限（字符）。再长的提示词图片模型也收不下
    static let promptLimit = 20_000
    /// 可选的补充要求、自定义的优化要求的长度上限（字符）
    static let noteLimit = 500
    /// 指定内容的长度上限（字符）：它可能是一整段画面描述
    static let contentLimit = 5000
    static let modelLimit = 200

    static let directions: [Direction] = [
        Direction(id: embed, name: "套用风格，嵌入指定内容", hint: "保留这条的风格与结构，画面内容换成你指定的",
                  // 这几条的顺序与措辞是对着真实模型试出来的：占位的说法放在最前面，模型才不会照着模板再留一排方括号；
                  // 「画面文字保留原文」必须限定在明确要出现在画面上的文字，否则模型会整段不翻译
                  instructions: """
                  把参考提示词当作风格与结构的模板，按它写一条新提示词，画面内容换成指定内容：
                  - 模板里占位用的方括号与变量（如 [COUNTRY NAME]、[SUBJECT]、[LANDMARK 1]、{argument …}）是新内容的落点：去掉括号，直接写出与指定内容相符的具体内容（如 a giant mecha、torii gate）。除 [中文]、[English] 这类段落标记和 JSON 数组这种结构本身的方括号外，新提示词里不要再出现方括号占位。
                  - 模板的结构、写法风格、用语、描述顺序，以及画面比例、分辨率、质量这类技术要求全部照搬，不漏段落，也不加入指定内容和模板里都没有的元素。
                  - 写到主体和场景的句子逐句改成新主体的对应描述；模板里逐项列举的元素和类别换成与新主体相符的项。指定内容提到的每个细节都写进模板里对应的位置，不要只在末尾另起一行罗列。
                  - 整条用模板的语言写：指定内容是另一种语言时，把它的意思译成模板的语言；只有指定内容明确要出现在画面上的文字（书名、标题、标语、招牌上的字）保留原文，不翻译不改写。
                  """,
                  temperature: 0.5, noteLabel: "指定内容", noteRequired: true, noteLimit: contentLimit),
        Direction(id: "detail", name: "丰富细节", hint: "补上主体、材质、环境的具体细节",
                  instructions: "在不改变主题和风格的前提下补充可画的细节：主体的外形与材质、服装或纹理、前景与背景的环境元素、空间层次。细节要具体，不要堆砌空泛的形容词。",
                  temperature: 0.7),
        Direction(id: "realistic", name: "提升真实感", hint: "向真实摄影靠拢：镜头、光线、质感",
                  instructions: "改写成真实摄影的描述：补上相机与镜头（焦段、光圈带来的景深）、光源的方向与软硬、材质的质感与合理的瑕疵；去掉卡通、插画、3D 渲染之类的用词，除非它是画面里的一件物品。",
                  temperature: 0.6),
        Direction(id: "composition", name: "优化构图", hint: "机位、视角、主体位置与留白",
                  instructions: "明确机位与视角（平视、俯拍、仰拍、航拍）、镜头焦段、主体在画面里的位置与大小、前中后景的安排、视线引导和留白；说明这样的宽高比适合怎样的构图。",
                  temperature: 0.6),
        Direction(id: "style", name: "强化风格", hint: "让风格特征更鲜明统一",
                  instructions: "判断原文的风格方向并把它强化：点明具体的艺术流派或媒介（如水彩、版画、胶片摄影、黏土渲染），补充笔触、色调、颗粒等风格特征；整条提示词的风格用词要统一，去掉互相冲突的风格。原文没有风格时，选一种最贴合内容的并保持克制。",
                  temperature: 0.75),
        Direction(id: "light", name: "光影氛围", hint: "时间、天气、色温与情绪",
                  instructions: "补充光线与氛围：时间（清晨、黄昏、深夜）、天气、主光源的方向与色温、阴影的软硬与浓淡、雾气或光晕；让整体氛围与原提示词的情绪一致。",
                  temperature: 0.7),
        Direction(id: "concise", name: "精简", hint: "去掉重复与冗余，留下画面核心",
                  instructions: "去掉重复、空泛和互相矛盾的描述，把长度压到原来的三分之一到一半；主体、画面文字、构图与风格等关键信息必须保留。",
                  temperature: 0.3),
        Direction(id: "text", name: "文字排版", hint: "画面里要出现的文字写清楚",
                  instructions: "这条提示词用于带文字的画面（海报、信息图、界面、包装）：把要出现在画面上的文字逐字写出来并放在引号里，说明每处文字的位置、层级、大小关系和字体气质；强调文字要清晰可读、拼写正确。原文没有指定文字内容时，按主题补上合适的短句。",
                  temperature: 0.5),
        Direction(id: "fix", name: "检查修正", hint: "纠正矛盾、歧义和做不到的要求",
                  instructions: "逐句检查：找出互相矛盾、指代不清、图像模型做不到的要求（比如连续动作、多个时间点、可交互的元素），在不改变原意的前提下改写或删去；语句写清楚，名词具体。",
                  temperature: 0.3),
        Direction(id: "translate", name: "译成英文", hint: "翻成地道的英文生图提示词",
                  instructions: "把提示词翻译成地道的英文生图提示词：用摄影、设计、插画行业惯用的说法，语序符合英文提示词的习惯。引号里要出现在画面上的文字不要翻译，{argument …} 这样的变量写法与 JSON 结构保持原样。原文已经是英文时只做润色。",
                  temperature: 0.3),
        Direction(id: custom, name: "自定义", hint: "自己写优化要求", instructions: "", temperature: 0.6,
                  noteLabel: "优化要求", noteRequired: true),
    ]

    static func direction(id: String) -> Direction? {
        directions.first { $0.id == id }
    }

    /// 模型要遵守的规则：这是文本到文本的工作，只输出新提示词，并沿用参考提示词的语言与结构
    static let systemPrompt = """
    你是一位资深的生图提示词工程师，做的是文本到文本的工作：读入一条参考提示词和一个优化方向，产出一条新的提示词，不涉及图片。

    要求：
    1. 只输出新提示词本身：不要解释，不要前言、标题、总结，不要加引号或代码块。
    2. 新提示词沿用参考提示词的语言和整体结构（JSON、逐条列表、分段都照原样），只改优化方向要求改的部分；主体、数量、要出现在画面上的文字、比例与分辨率这些关键信息不能丢。
    3. 引号里画面文字的写法照原样处理；{argument …} 这样的变量写法，改写要求没有让你填值时保持原样。
    4. 优化方向没有要求时，不要加入参考提示词里没有的品牌、名人和具体人物。
    """

    /// 一条校验过的请求：参考提示词、方向、note（补充要求 / 指定内容 / 优化要求）、模型
    struct Request: Equatable {
        var prompt: String
        var direction: Direction
        var note: String?
        /// 「供应商/模型」或不带前缀的模型名；nil 表示用默认模型
        var model: String?
    }

    enum ValidationError: LocalizedError, Equatable {
        case emptyPrompt
        case promptTooLong
        case unknownDirection
        /// 方向名、note 在这个方向里的叫法
        case missingNote(String, String)
        /// note 的叫法、上限
        case noteTooLong(String, Int)
        case modelTooLong

        var errorDescription: String? {
            switch self {
            case .emptyPrompt: return "prompt 不能为空"
            case .promptTooLong: return "提示词太长：最多 \(promptLimit) 个字符"
            case .unknownDirection: return "未知的优化方向。可选：\(directions.map { "\($0.id)（\($0.name)）" }.joined(separator: "、"))"
            case .missingNote(let name, let label): return "「\(name)」需要先写明\(label)（note）"
            case .noteTooLong(let label, let limit): return "\(label)太长：最多 \(limit) 个字符"
            case .modelTooLong: return "model 太长"
            }
        }
    }

    /// 校验并整理参数。多余的首尾空白与换行在这里去掉
    static func request(prompt: String?, directionID: String?, note: String?, model: String?) throws -> Request {
        let text = (prompt ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw ValidationError.emptyPrompt }
        guard text.count <= promptLimit else { throw ValidationError.promptTooLong }
        guard let direction = direction(id: (directionID ?? "").trimmingCharacters(in: .whitespaces)) else {
            throw ValidationError.unknownDirection
        }
        let requirement = note?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard requirement.count <= direction.noteLimit else { throw ValidationError.noteTooLong(direction.noteLabel, direction.noteLimit) }
        if direction.noteRequired, requirement.isEmpty { throw ValidationError.missingNote(direction.name, direction.noteLabel) }
        let name = model?.trimmingCharacters(in: .whitespaces) ?? ""
        guard name.count <= modelLimit else { throw ValidationError.modelTooLong }
        return Request(prompt: text, direction: direction, note: requirement.isEmpty ? nil : requirement,
                       model: name.isEmpty ? nil : name)
    }

    /// 给模型的用户消息，每样东西各成一段
    static func userMessage(_ request: Request) -> String {
        let direction = request.direction
        var sections: [(String, String)] = [("优化方向", direction.name)]
        switch direction.id {
        case embed:
            // 指定内容放在模板前面：模型先读到要画什么，再读风格模板
            sections.append(("改写要求", direction.instructions))
            sections.append(("指定内容", request.note ?? ""))
            sections.append(("参考提示词（风格模板）", request.prompt))
        case custom:
            sections.append(("改写要求", request.note ?? ""))
            sections.append(("参考提示词", request.prompt))
        default:
            sections.append(("改写要求", direction.instructions + (request.note.map { "\n补充要求：" + $0 } ?? "")))
            sections.append(("参考提示词", request.prompt))
        }
        return sections.map { "【\($0.0)】\n\($0.1)" }.joined(separator: "\n\n")
    }

    /// 输出长度的上限：按参考提示词与 note 的长度放宽，封顶 8192。新提示词与模板差不多长，不会超过两三倍
    static func maxCompletionTokens(prompt: String, note: String? = nil) -> Int {
        let size = prompt.count + ((note ?? "").count + 1) / 2
        return min(8192, max(1024, size * 5 / 2 + 256))
    }

    /// OpenAI 形状的请求体。strict 为 false 时不带温度与输出上限：个别模型只接受它们的默认值。
    /// outputLimit 用来换一个输出上限（输出被截断后放宽重试时用）
    static func body(_ request: Request, model: String, strict: Bool = true, outputLimit: Int? = nil) throws -> Data {
        var object: [String: Any] = [
            "model": model,
            "stream": false,
            "messages": [
                ["role": "system", "content": systemPrompt],
                ["role": "user", "content": userMessage(request)],
            ] as [[String: Any]],
        ]
        if strict {
            object["temperature"] = request.direction.temperature
            object["max_completion_tokens"] = outputLimit ?? maxCompletionTokens(prompt: request.prompt, note: request.note)
        }
        return try JSONSerialization.data(withJSONObject: object)
    }

    /// 输出被截断后重试时用的上限：一次放到足够宽，免得再截一次。模型的上限都比这高得多
    static func widerLimit(_ limit: Int) -> Int {
        min(limit * 4, 32_768)
    }

    /// 模型的输出是不是顶到了长度上限。顶到了说明新提示词被截断，不能当结果用。
    /// limit 是这次请求给的输出上限；0 表示请求没给上限
    static func isTruncated(_ data: Data, limit: Int) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choice = (object["choices"] as? [[String: Any]])?.first else { return false }
        switch choice["finish_reason"] as? String {
        case "length": return true
        case "stop": return false
        default: break
        }
        // 上游没说为什么停：输出正好用完了上限也算
        guard limit > 0, let tokens = (object["usage"] as? [String: Any])?["completion_tokens"] as? Int else { return false }
        return tokens >= limit
    }

    // MARK: 结果

    struct Output: Equatable {
        var prompt: String
        var inputTokens: Int?
        var outputTokens: Int?
        /// 上游报的这次花费（美元）；上游没报就是 nil
        var costUSD: Double?
    }

    /// 从对话补全的响应里取出改写结果。取不到可用的文本时返回 nil
    static func parse(_ data: Data, original prompt: String) -> Output? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = object["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any] else { return nil }
        // 内容多半是一个字符串，也有拆成 [{type, text}] 几段的
        let content = message["content"]
        var text: String?
        if let string = content as? String {
            text = string
        } else if let parts = content as? [[String: Any]] {
            text = parts.compactMap { $0["text"] as? String }.joined()
        }
        guard let text else { return nil }
        let cleaned = clean(text, original: prompt)
        guard !cleaned.isEmpty else { return nil }
        let usage = object["usage"] as? [String: Any]
        let cost = (usage?["cost"] as? [String: Any])?["usd"] as? Double
        return Output(prompt: cleaned,
                      inputTokens: usage?["prompt_tokens"] as? Int,
                      outputTokens: usage?["completion_tokens"] as? Int,
                      costUSD: cost)
    }

    /// 去掉模型可能带上的东西：思考内容、代码块围栏、开头的「优化后的提示词：」、包住整段的外层引号
    static func clean(_ text: String, original prompt: String) -> String {
        var result = text
        // 思考内容：成对的整段去掉；只有开头的说明思考没结束，后面的内容不能信
        if let range = result.range(of: "(?s)<think>.*?</think>", options: .regularExpression) {
            result.replaceSubrange(range, with: "")
        } else if let range = result.range(of: "(?s)<think>.*", options: .regularExpression) {
            result.replaceSubrange(range, with: "")
        }
        result = stripFences(result)
        result = stripLabel(result)
        result = stripWrappingQuotes(result, original: prompt)
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func stripFences(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("```"), trimmed.hasSuffix("```"), trimmed.count > 6 else { return trimmed }
        var inner = trimmed.dropFirst(3)
        // 开头的围栏可能带着语言名
        if let newline = inner.firstIndex(of: "\n") { inner = inner[inner.index(after: newline)...] }
        guard inner.count > 3 else { return trimmed }
        return String(inner.dropLast(3))
    }

    private static let labelPatterns = [
        // 优化后的提示词： / 新提示词： / 翻译如下：
        #"^\s*\**\s*(?:(?:优化|改写|润色|翻译|调整)(?:过后|之后|后的|过的|后|过)?的?|新的?)(?:英文|中文|生图|图像生成|图像|画面)?(?:提示词|Prompt)(?:如下)?\**\s*[:：]\**\s*"#,
        // Optimized prompt: / Here is the rewritten prompt: / New prompt:
        #"^\s*\**\s*(?:Here(?:'s| is)\s+)?(?:The\s+)?(?:optimized|refined|improved|enhanced|rewritten|revised|polished|translated|updated|new)\s+(?:version\s+of\s+the\s+)?(?:image\s+|stable\s+diffusion\s+)?prompt\**\s*[:：]\**\s*"#,
    ]

    private static func stripLabel(_ text: String) -> String {
        // 开头一行只有「某某提示词：」这样的标签时去掉它；正文里正常的句子不受影响
        for pattern in labelPatterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { continue }
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: min(range.length, 80))),
                  let found = Range(match.range, in: text) else { continue }
            var rest = text[found.upperBound...]
            // 标签自己占一行时，把它后面的换行也带走
            while rest.first == "\n" || rest.first == "\r" { rest = rest.dropFirst() }
            return String(rest)
        }
        return text
    }

    private static let quotePairs: [Character: Character] = ["\"": "\"", "“": "”", "「": "」", "『": "』", "`": "`"]

    private static func stripWrappingQuotes(_ text: String, original prompt: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > 2, let first = trimmed.first, let last = trimmed.last,
              quotePairs[first] == last, !prompt.hasPrefix(String(first)) else { return trimmed }
        return String(trimmed.dropFirst().dropLast())
    }
}
