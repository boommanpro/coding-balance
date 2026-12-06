import XCTest
@testable import CodingBalance

/// 提示词二次优化里与网络无关的部分：参数校验、请求体、给模型的消息、结果清洗
final class PromptRefineTests: XCTestCase {
    private func request(_ direction: String = "detail", prompt: String = "一只猫", note: String? = nil,
                         model: String? = nil) throws -> PromptRefine.Request {
        try PromptRefine.request(prompt: prompt, directionID: direction, note: note, model: model)
    }

    private func messages(_ data: Data) throws -> [[String: Any]] {
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        return try XCTUnwrap(root["messages"] as? [[String: Any]])
    }

    private func parse(_ json: String, original: String = "一只猫") throws -> PromptRefine.Output? {
        try PromptRefine.parse(Data(json.utf8), original: original)
    }

    // MARK: 模型与方向

    func testModelsAreExactlyTheTwoNamedOnes() {
        XCTAssertEqual(PromptRefine.models, ["deepseek-v4-1-flash-1017", "claude-opus-5-5"], "按这个顺序排，第一个是默认模型")
    }

    func testDirectionsAreComplete() {
        XCTAssertEqual(PromptRefine.directions.map { $0.id },
                       ["embed", "detail", "realistic", "composition", "style", "light", "concise", "text", "fix", "translate", "custom"])
        XCTAssertEqual(PromptRefine.directions.count, Set(PromptRefine.directions.map { $0.id.lowercased() }).count, "id 互不重复")
        XCTAssertEqual(PromptRefine.directions.first?.id, PromptRefine.embed, "套用风格排在第一个：它是最常用的")
        for direction in PromptRefine.directions {
            XCTAssertFalse(direction.name.isEmpty)
            XCTAssertFalse(direction.hint.isEmpty)
            XCTAssertTrue((0.0...1.0).contains(direction.temperature), direction.id)
            XCTAssertFalse(direction.noteLabel.isEmpty, direction.id)
            // 自定义方向的改写要求由调用方给
            if direction.id == PromptRefine.custom { XCTAssertTrue(direction.instructions.isEmpty) }
            else { XCTAssertFalse(direction.instructions.isEmpty, direction.id) }
        }
        // 只有套用风格与自定义必须写 note
        XCTAssertEqual(PromptRefine.directions.filter { $0.noteRequired }.map { $0.id }, ["embed", "custom"])
        XCTAssertEqual(PromptRefine.direction(id: PromptRefine.embed)?.noteLabel, "指定内容")
        XCTAssertEqual(PromptRefine.direction(id: PromptRefine.custom)?.noteLabel, "优化要求")
        XCTAssertEqual(PromptRefine.direction(id: "detail")?.noteLabel, "补充要求")
        XCTAssertEqual(PromptRefine.direction(id: "FIX")?.id, nil, "id 区分大小写，不猜")
        XCTAssertEqual(PromptRefine.direction(id: "fix")?.name, "检查修正")
    }

    func testRequestIsTrimmedAndValidated() throws {
        let ok = try request(" translate ", prompt: "  一只猫\n", note: " 保留「喵」 ", model: " venice/chat ")
        XCTAssertEqual(ok.prompt, "一只猫")
        XCTAssertEqual(ok.direction.id, "translate")
        XCTAssertEqual(ok.note, "保留「喵」")
        XCTAssertEqual(ok.model, "venice/chat")

        XCTAssertThrowsError(try request(prompt: " \n ")) { XCTAssertEqual($0 as? PromptRefine.ValidationError, .emptyPrompt) }
        XCTAssertThrowsError(try request(prompt: String(repeating: "猫", count: PromptRefine.promptLimit + 1))) {
            XCTAssertEqual($0 as? PromptRefine.ValidationError, .promptTooLong)
        }
        XCTAssertThrowsError(try request("nope")) { XCTAssertEqual($0 as? PromptRefine.ValidationError, .unknownDirection) }

        // 套用风格必须写指定内容；自定义必须写优化要求
        XCTAssertThrowsError(try request("embed")) {
            XCTAssertEqual($0 as? PromptRefine.ValidationError, .missingNote("套用风格，嵌入指定内容", "指定内容"))
        }
        XCTAssertThrowsError(try request("embed", note: " \n ")) {
            XCTAssertEqual($0 as? PromptRefine.ValidationError, .missingNote("套用风格，嵌入指定内容", "指定内容"))
        }
        XCTAssertThrowsError(try request("custom")) { XCTAssertEqual($0 as? PromptRefine.ValidationError, .missingNote("自定义", "优化要求")) }
        XCTAssertThrowsError(try request("custom", note: String(repeating: "要", count: PromptRefine.noteLimit + 1))) {
            XCTAssertEqual($0 as? PromptRefine.ValidationError, .noteTooLong("优化要求", PromptRefine.noteLimit))
        }
        // 指定内容可以是一整段画面描述
        XCTAssertNoThrow(try request("embed", note: String(repeating: "要", count: 2000)))
        XCTAssertThrowsError(try request("embed", note: String(repeating: "要", count: PromptRefine.contentLimit + 1))) {
            XCTAssertEqual($0 as? PromptRefine.ValidationError, .noteTooLong("指定内容", PromptRefine.contentLimit))
        }
        XCTAssertThrowsError(try request("detail", note: String(repeating: "要", count: PromptRefine.noteLimit + 1))) {
            XCTAssertEqual($0 as? PromptRefine.ValidationError, .noteTooLong("补充要求", PromptRefine.noteLimit))
        }
        XCTAssertThrowsError(try request(model: String(repeating: "m", count: PromptRefine.modelLimit + 1))) {
            XCTAssertEqual($0 as? PromptRefine.ValidationError, .modelTooLong)
        }
        // 空白去掉后什么都没有的补充要求与模型名，当作没给
        XCTAssertNil(try request("detail", note: " \n ").note)
        XCTAssertNil(try request("detail", model: " ").model)
    }

    // MARK: 给模型的消息

    func testBodyIsAnOpenAIShapeChatCompletion() throws {
        let request = try self.request("translate", prompt: "一只猫")
        let data = try PromptRefine.body(request, model: "chat-x")
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["model"] as? String, "chat-x")
        XCTAssertEqual(object["stream"] as? Bool, false)
        XCTAssertEqual(object["temperature"] as? Double, 0.3)
        XCTAssertEqual(object["max_completion_tokens"] as? Int, 1024, "短提示词保底 1024")
        let messages = try messages(data)
        XCTAssertEqual(messages.map { $0["role"] as? String }, ["system", "user"])
        XCTAssertEqual(messages[0]["content"] as? String, PromptRefine.systemPrompt)
        XCTAssertTrue((messages[0]["content"] as? String ?? "").contains("文本到文本"), "说清楚这是文生文的工作")
        let user = try XCTUnwrap(messages[1]["content"] as? String)
        // 每段的标题与内容各占一行：内容可能是多行的
        XCTAssertEqual(user, "【优化方向】\n译成英文\n\n【改写要求】\n" + PromptRefine.direction(id: "translate")!.instructions + "\n\n【参考提示词】\n一只猫")
        XCTAssertTrue(user.hasSuffix("\n\n【参考提示词】\n一只猫"), "参考提示词放在最后一段，前面是对它的改写要求")
    }

    func testBodyCarriesTheNoteAndKeepsThePromptVerbatim() throws {
        let prompt = "第一行 {argument name}\n\n第三行 \"引号里的画面文字\""
        let withNote = try messages(try PromptRefine.body(try request("detail", prompt: prompt, note: "保留留白"), model: "m"))
        let user = try XCTUnwrap(withNote.last?["content"] as? String)
        XCTAssertTrue(user.contains("\n补充要求：保留留白\n"))
        XCTAssertTrue(user.hasSuffix("【参考提示词】\n" + prompt), "提示词里的换行、引号、变量写法原样交给模型")

        // 自定义方向：note 就是改写要求
        let custom = try XCTUnwrap(try messages(try PromptRefine.body(try request("custom", prompt: "一只猫", note: "改成赛博朋克风"), model: "m"))
            .last?["content"] as? String)
        XCTAssertEqual(custom, "【优化方向】\n自定义\n\n【改写要求】\n改成赛博朋克风\n\n【参考提示词】\n一只猫", "自定义方向的改写要求就是 note")

        // 放宽版不带温度与输出上限
        let relaxed = try XCTUnwrap(JSONSerialization.jsonObject(with: try PromptRefine.body(request(), model: "m", strict: false)) as? [String: Any])
        XCTAssertNil(relaxed["temperature"])
        XCTAssertNil(relaxed["max_completion_tokens"])
        XCTAssertEqual((relaxed["messages"] as? [[String: Any]])?.count, 2, "放宽的只是参数，消息不变")
    }

    func testEmbedMessageTreatsThePromptAsAStyleTemplate() throws {
        let template = "Role: Infographic designer.\nTask: Create a \"{argument name=\"主题\" default=\"海洋生物\"}\" infographic.\nAspect Ratio: 3:4."
        let data = try PromptRefine.body(try request("embed", prompt: template, note: " 深海图鉴，主角是大王乌贼，标题「大王乌贼」 "), model: "m")
        let user = try XCTUnwrap(try messages(data).last?["content"] as? String)
        // 指定内容在前、模板在后：模型先读到要画什么，再读风格模板；首尾空白已去掉
        XCTAssertTrue(user.hasPrefix("【优化方向】\n套用风格，嵌入指定内容\n\n【改写要求】\n"))
        XCTAssertTrue(user.contains("\n\n【指定内容】\n深海图鉴，主角是大王乌贼，标题「大王乌贼」\n\n【参考提示词（风格模板）】\n"))
        XCTAssertTrue(user.hasSuffix(template), "模板原样交给模型，包括变量写法与换行")
        XCTAssertTrue(user.contains("画面内容换成指定内容"), "改写要求里写明是把内容换掉，不是润色")
        // 这两句是对着真实模型试出来的：不说清楚，模型会照着模板再留一排方括号，或把整段指定内容原样贴进英文提示词
        XCTAssertTrue(user.contains("不要再出现方括号占位"), "模板里的占位要换成具体内容")
        XCTAssertTrue(user.contains("把它的意思译成模板的语言"), "整条用模板的语言写")
        XCTAssertTrue(user.contains("保留原文，不翻译不改写"), "指定内容里要出现在画面上的文字不翻译")
        XCTAssertEqual(try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])["temperature"] as? Double, 0.5)
    }

    func testOutputLimitGrowsWithThePromptAndIsCapped() {
        XCTAssertEqual(PromptRefine.maxCompletionTokens(prompt: "一只猫"), 1024)
        XCTAssertEqual(PromptRefine.maxCompletionTokens(prompt: String(repeating: "猫", count: 1000)), 2756)
        XCTAssertEqual(PromptRefine.maxCompletionTokens(prompt: "一只猫", note: String(repeating: "要", count: 1000)), 1513, "指定内容也算进去")
        XCTAssertEqual(PromptRefine.maxCompletionTokens(prompt: String(repeating: "猫", count: 9000)), 8192)
    }

    func testWiderLimitAndOverridingTheOutputLimit() throws {
        XCTAssertEqual(PromptRefine.widerLimit(1024), 4096)
        XCTAssertEqual(PromptRefine.widerLimit(8192), 32_768, "放宽后一次放到足够宽")
        XCTAssertEqual(PromptRefine.widerLimit(40_000), 32_768, "不超过模型能接受的范围")
        let request = try self.request("detail", prompt: "一只猫")
        let wider = try XCTUnwrap(JSONSerialization.jsonObject(with: try PromptRefine.body(request, model: "m", outputLimit: 4096)) as? [String: Any])
        XCTAssertEqual(wider["max_completion_tokens"] as? Int, 4096)
        XCTAssertEqual((wider["messages"] as? [[String: Any]])?.count, 2, "换上限不动消息")
    }

    func testTruncationIsDetectedFromTheFinishReasonOrTheLimit() {
        let cut = Data(ImageFixtures.chatCompletion("一只猫", output: 1024, finish: "length").utf8)
        let full = Data(ImageFixtures.chatCompletion("一只猫", output: 300, finish: "stop").utf8)
        let unexplained = Data(ImageFixtures.chatCompletion("一只猫", output: 1024).utf8)
        XCTAssertTrue(PromptRefine.isTruncated(cut, limit: 4096), "上游说是长度用完，信它")
        XCTAssertTrue(PromptRefine.isTruncated(unexplained, limit: 1024), "上游没说为什么停：正好用完上限也算")
        XCTAssertFalse(PromptRefine.isTruncated(unexplained, limit: 0), "没给上限就无从判断")
        XCTAssertFalse(PromptRefine.isTruncated(full, limit: 1024), "上游说是正常结束")
        XCTAssertFalse(PromptRefine.isTruncated(Data(ImageFixtures.chatCompletion("一只猫", output: 300).utf8), limit: 1024))
        XCTAssertFalse(PromptRefine.isTruncated(Data("not json".utf8), limit: 1024))
    }

    // MARK: 结果

    func testParseTakesTheFirstChoiceContent() throws {
        let output = try XCTUnwrap(parse(#"{"choices":[{"message":{"role":"assistant","content":"a cat on a sofa"}}],"usage":{"prompt_tokens":12,"completion_tokens":34,"cost":{"usd":0.0012}}}"#))
        XCTAssertEqual(output, PromptRefine.Output(prompt: "a cat on a sofa", inputTokens: 12, outputTokens: 34, costUSD: 0.0012))

        // 内容拆成几段时拼起来；上游没报用量与花费就是空
        let parts = try XCTUnwrap(parse(#"{"choices":[{"message":{"content":[{"type":"text","text":"a "},{"type":"text","text":"cat"}]}}]}"#))
        XCTAssertEqual(parts.prompt, "a cat")
        XCTAssertNil(parts.inputTokens)
        XCTAssertNil(parts.outputTokens)
        XCTAssertNil(parts.costUSD)

        // 取不到可用的内容：没有选项、内容为空、不是 JSON、没有 message
        for json in [#"{"choices":[]}"#, #"{"choices":[{"message":{"content":"   "}}]}"#, "not json", #"{"object":"chat.completion"}"#] {
            XCTAssertNil(try parse(json), json)
        }
    }

    func testCleanRemovesWhatModelsAddAroundTheAnswer() {
        func cleaned(_ text: String, original: String = "一只猫") -> String { PromptRefine.clean(text, original: original) }
        XCTAssertEqual(cleaned("<think>用户想要一只猫…</think>\n\n一只橘猫坐在窗台上"), "一只橘猫坐在窗台上")
        XCTAssertEqual(cleaned("一只猫 <think>先想想</think> 坐在窗台上"), "一只猫  坐在窗台上")
        XCTAssertEqual(cleaned("<think>思考还没结束"), "", "思考没结束时后面的内容不能信")
        XCTAssertEqual(cleaned("```\n一只橘猫\n```"), "一只橘猫")
        XCTAssertEqual(cleaned("```text\n一只橘猫\n```"), "一只橘猫")
        XCTAssertEqual(cleaned("  \n一只橘猫\n  "), "一只橘猫")
        XCTAssertEqual(cleaned("优化后的提示词：\n一只橘猫"), "一只橘猫")
        XCTAssertEqual(cleaned("**优化后的英文提示词:** a cat"), "a cat")
        XCTAssertEqual(cleaned("新提示词：\n一只橘猫"), "一只橘猫", "套用风格的方向下模型多半这样开头")
        XCTAssertEqual(cleaned("改写结果如下：a cat"), "改写结果如下：a cat", "不在清单里的开头不动")
        XCTAssertEqual(cleaned("Here is the rewritten prompt:\na cat"), "a cat")
        XCTAssertEqual(cleaned("Optimized prompt: a cat"), "a cat")
        XCTAssertEqual(cleaned("“一只橘猫”"), "一只橘猫")
        XCTAssertEqual(cleaned("\"a cat\"", original: "一只猫"), "a cat")
        // 原文本来就用引号开头：不去掉，那是提示词的一部分
        XCTAssertEqual(cleaned("\"Hello World\" 的招牌", original: "\"Hello World\" 的招牌"), "\"Hello World\" 的招牌")
        // 正文里正常的句子不受影响
        XCTAssertEqual(cleaned("画面提示词：一只猫"), "画面提示词：一只猫")
        XCTAssertEqual(cleaned("一只猫，\"你好\" 写在牌子上"), "一只猫，\"你好\" 写在牌子上")
        XCTAssertEqual(cleaned("a sign says \"Hello\""), "a sign says \"Hello\"")
    }
}
