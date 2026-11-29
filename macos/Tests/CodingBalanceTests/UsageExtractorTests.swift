import XCTest
@testable import CodingBalance

final class UsageExtractorTests: XCTestCase {
    private func extract(_ text: String, contentType: String, style: UsageExtractor.Style = .anthropic) -> TokenUsage? {
        var extractor = UsageExtractor(contentType: contentType, style: style)
        // 按不规则的小块喂进去，验证跨块拼接
        let bytes = Array(text.utf8)
        let sizes = [3, 7, 1, 11, 5]
        var offset = 0
        var index = 0
        while offset < bytes.count {
            let size = min(bytes.count - offset, sizes[index % sizes.count])
            extractor.feed(Data(bytes[offset..<offset + size]))
            offset += size
            index += 1
        }
        return extractor.finish()
    }

    func testAnthropicStream() {
        let stream = """
        event: message_start
        data: {"type":"message_start","message":{"id":"msg_1","usage":{"input_tokens":4,"cache_read_input_tokens":1100,"cache_creation_input_tokens":36,"output_tokens":1}}}

        event: content_block_delta
        data: {"type":"content_block_delta","delta":{"type":"text_delta","text":"hello"}}

        event: message_delta
        data: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":42}}

        event: message_stop
        data: {"type":"message_stop"}


        """
        let usage = extract(stream, contentType: "text/event-stream; charset=utf-8")
        // Anthropic 的 input_tokens 不含缓存部分
        XCTAssertEqual(usage, TokenUsage(input: 4 + 1100 + 36, cached: 1100, output: 42))
    }

    func testOpenAIChatStream() {
        let stream = """
        data: {"id":"c1","choices":[{"delta":{"content":"hi"}}]}

        data: {"id":"c1","choices":[{"delta":{"content":"!"}}]}

        data: {"id":"c1","choices":[],"usage":{"prompt_tokens":1204,"completion_tokens":356,"prompt_tokens_details":{"cached_tokens":300}}}

        data: [DONE]


        """
        XCTAssertEqual(extract(stream, contentType: "text/event-stream", style: .openAI),
                       TokenUsage(input: 1204, cached: 300, output: 356))
    }

    func testResponsesStream() {
        let stream = """
        event: response.output_text.delta
        data: {"type":"response.output_text.delta","delta":"hi"}

        event: response.completed
        data: {"type":"response.completed","response":{"id":"r1","status":"completed","usage":{"input_tokens":22410,"output_tokens":1870,"input_tokens_details":{"cached_tokens":19800}}}}


        """
        XCTAssertEqual(extract(stream, contentType: "text/event-stream", style: .openAI),
                       TokenUsage(input: 22410, cached: 19800, output: 1870))
    }

    func testNonStreamJSON() {
        let body = #"{"id":"c1","choices":[{"message":{"role":"assistant","content":"ok"}}],"usage":{"prompt_tokens":612,"completion_tokens":146,"total_tokens":758,"prompt_tokens_details":null}}"#
        XCTAssertEqual(extract(body, contentType: "application/json", style: .openAI),
                       TokenUsage(input: 612, cached: 0, output: 146))
    }

    func testLargeNonStreamJSONWithUsageAtTheEnd() {
        // 长回答的 JSON 远超开头缓冲，usage 在结尾
        let filler = String(repeating: "x", count: 200 * 1024)
        let body = #"{"choices":[{"message":{"content":"\#(filler)"}}],"usage":{"prompt_tokens":9,"completion_tokens":50000}}"#
        XCTAssertEqual(extract(body, contentType: "application/json", style: .openAI),
                       TokenUsage(input: 9, cached: 0, output: 50000))
    }

    func testUsageTextInsideContentIsNotCounted() {
        // 模型输出里恰好出现 "usage" 字样，但不是用量对象
        let body = #"{"choices":[{"message":{"content":"the \"usage\" field is documented here: {\"a\":1}"}}],"usage":{"prompt_tokens":3,"completion_tokens":4}}"#
        XCTAssertEqual(extract(body, contentType: "application/json", style: .openAI),
                       TokenUsage(input: 3, cached: 0, output: 4))
    }

    func testNoUsage() {
        XCTAssertNil(extract("data: {\"type\":\"ping\"}\n\n", contentType: "text/event-stream"))
        XCTAssertNil(extract("{}", contentType: "application/json"))
        XCTAssertNil(extract("plain text", contentType: "text/plain"))
    }
}
