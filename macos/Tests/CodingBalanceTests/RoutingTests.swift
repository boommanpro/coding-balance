import XCTest
@testable import CodingBalance

final class RoutingTests: XCTestCase {
    // MARK: 请求头解析

    func testParsesRequestHead() throws {
        let raw = "POST /v1/messages?beta=true HTTP/1.1\r\nHost: 127.0.0.1:18790\r\nContent-Type: application/json\r\n"
            + "Authorization: Bearer abc\r\n\r\n"
        let data = Data(raw.utf8)
        XCTAssertEqual(HTTPParser.headEnd(in: data), data.count)

        let head = try HTTPParser.parseRequestHead(Data(data.prefix(data.count - 4)))
        XCTAssertEqual(head.method, "POST")
        XCTAssertEqual(head.target, "/v1/messages?beta=true")
        XCTAssertEqual(head.path, "/v1/messages")
        XCTAssertEqual(head.query, "beta=true")
        XCTAssertEqual(head.version, "HTTP/1.1")
        // 头名不区分大小写
        XCTAssertEqual(head.header("content-TYPE"), "application/json")
        XCTAssertEqual(head.header("AUTHORIZATION"), "Bearer abc")
        XCTAssertNil(head.header("X-Missing"))
        XCTAssertTrue(head.keepAlive)
        XCTAssertFalse(head.expectsContinue)
    }

    func testHeadEndIgnoresPartialHead() {
        XCTAssertNil(HTTPParser.headEnd(in: Data("POST / HTTP/1.1\r\nHost: x\r\n".utf8)))
        XCTAssertEqual(HTTPParser.headEnd(in: Data("\r\n\r\nOK".utf8)), 4)
    }

    func testKeepAliveRules() throws {
        func keepAlive(_ firstLine: String, _ headers: [String]) throws -> Bool {
            let raw = ([firstLine] + headers + ["", ""]).joined(separator: "\r\n")
            return try HTTPParser.parseRequestHead(Data(raw.utf8)).keepAlive
        }
        XCTAssertTrue(try keepAlive("GET / HTTP/1.1", ["Host: x"]))
        XCTAssertFalse(try keepAlive("GET / HTTP/1.1", ["Host: x", "Connection: close"]))
        XCTAssertFalse(try keepAlive("GET / HTTP/1.0", ["Host: x"]))
        XCTAssertTrue(try keepAlive("GET / HTTP/1.0", ["Host: x", "Connection: keep-alive"]))
    }

    func testBodyFramingHeaders() throws {
        func head(_ headers: [String]) throws -> HTTPRequestHead {
            try HTTPParser.parseRequestHead(Data((["POST / HTTP/1.1", "Host: x"] + headers + ["", ""]).joined(separator: "\r\n").utf8))
        }
        XCTAssertEqual(try head(["Content-Length: 42"]).contentLength, 42)
        XCTAssertNil(try head([]).contentLength)
        XCTAssertTrue(try head(["Transfer-Encoding: chunked"]).isChunked)
        XCTAssertTrue(try head(["Expect: 100-continue"]).expectsContinue)
    }

    func testRejectsMalformedHeads() {
        for raw in ["\r\n\r\n", "GET\r\n\r\n", "GET /\r\n\r\n", "get / HTTP/1.1\r\n\r\n", "GET HTTP/1.1\r\n\r\n",
                    "GET / HTTP/1.1\r\nBad-Header\r\n\r\n", "GET / HTTP/1.1\r\n:x\r\n\r\n"] {
            XCTAssertThrowsError(try HTTPParser.parseRequestHead(Data(raw.utf8)), raw)
        }
        // HTTP/2 不在支持范围内
        XCTAssertThrowsError(try HTTPParser.parseRequestHead(Data("GET / HTTP/2.0\r\n\r\n".utf8)))
    }

    // MARK: Host 校验

    func testHostRulesAcceptOnlyLoopback() {
        for host in ["127.0.0.1:18790", "127.0.0.1", "localhost:18790", "LOCALHOST", "[::1]:8080", "app.localhost:1"] {
            XCTAssertTrue(HostRules.isLocal(host), host)
        }
        for host in ["evil.example", "127.0.0.1.evil.example", "localhost.evil.example", "192.168.1.5:18790",
                     "127.0.0.2", "0.0.0.0:18790", "", "[::1", "[::1].evil.example:80"] {
            XCTAssertFalse(HostRules.isLocal(host), host)
        }
        XCTAssertFalse(HostRules.isLocal(nil))
    }

    // MARK: 路由解析

    func testRouteResolver() {
        func route(_ path: String) -> ResolvedRoute? { RouteResolver.resolve(path: path) }

        XCTAssertEqual(route("/v1/messages"), ResolvedRoute(proto: .anthropic, provider: nil, upstreamPath: "/v1/messages"))
        XCTAssertEqual(route("/v1/chat/completions"), ResolvedRoute(proto: .openai, provider: nil, upstreamPath: "/chat/completions"))
        XCTAssertEqual(route("/v1/responses"), ResolvedRoute(proto: .openai, provider: nil, upstreamPath: "/responses"))
        XCTAssertEqual(route("/v1/models"), ResolvedRoute(proto: .openai, provider: nil, upstreamPath: "/models"))

        XCTAssertEqual(route("/ark/anthropic/v1/messages"),
                       ResolvedRoute(proto: .anthropic, provider: .ark, upstreamPath: "/v1/messages"))
        XCTAssertEqual(route("/ark/openai/v1/chat/completions"),
                       ResolvedRoute(proto: .openai, provider: .ark, upstreamPath: "/chat/completions"))
        XCTAssertEqual(route("/ark/openai/models"),
                       ResolvedRoute(proto: .openai, provider: .ark, upstreamPath: "/models"))
        XCTAssertEqual(route("/venice/v1/chat/completions"),
                       ResolvedRoute(proto: .openai, provider: .venice, upstreamPath: "/chat/completions"))

        for path in ["/", "/health", "/v1", "/v1beta/models", "/arkx/v1/messages", "/venice", "/ark/anthropic", "/ark/openai", "/messages"] {
            XCTAssertNil(route(path), path)
        }
    }

    func testUpstreamURL() {
        let base = URL(string: "https://ark.cn-beijing.volces.com/api/coding/v3")!
        XCTAssertEqual(RouteResolver.upstreamURL(base: base, path: "/chat/completions", query: nil)?.absoluteString,
                       "https://ark.cn-beijing.volces.com/api/coding/v3/chat/completions")
        XCTAssertEqual(RouteResolver.upstreamURL(base: base, path: "/models", query: "limit=10")?.absoluteString,
                       "https://ark.cn-beijing.volces.com/api/coding/v3/models?limit=10")
    }

    func testInferenceEndpoints() {
        XCTAssertEqual(InferenceEndpoints.upstream(provider: .ark, proto: .anthropic)?.absoluteString,
                       "https://ark.cn-beijing.volces.com/api/coding")
        XCTAssertEqual(InferenceEndpoints.upstream(provider: .ark, proto: .openai)?.absoluteString,
                       "https://ark.cn-beijing.volces.com/api/coding/v3")
        XCTAssertEqual(InferenceEndpoints.upstream(provider: .venice, proto: .openai)?.absoluteString,
                       "https://api.venice.ai/api/v1")
        // Venice 不提供 Anthropic 协议
        XCTAssertNil(InferenceEndpoints.upstream(provider: .venice, proto: .anthropic))
    }

    // MARK: 模型名前缀

    func testModelPrefix() {
        XCTAssertEqual(ModelRouting.providerPrefix(of: "venice/deepseek-v4-pro")?.provider, .venice)
        XCTAssertEqual(ModelRouting.providerPrefix(of: "venice/deepseek-v4-pro")?.model, "deepseek-v4-pro")
        XCTAssertEqual(ModelRouting.providerPrefix(of: "ARK/GLM-5.1")?.provider, .ark)
        XCTAssertEqual(ModelRouting.providerPrefix(of: "ARK/GLM-5.1")?.model, "GLM-5.1")
        XCTAssertNil(ModelRouting.providerPrefix(of: "kimi-k2.6"))
        XCTAssertNil(ModelRouting.providerPrefix(of: "veniceous/x"))
        XCTAssertNil(ModelRouting.providerPrefix(of: "venice/"))
    }

    // MARK: 请求体解析

    func testParsesAnthropicBody() {
        let body = #"{"model":"kimi-k2.6","stream":true,"max_tokens":1024,"metadata":{"user_id":"user_abc_account_xyz_session_11111111-2222-3333-4444-555555555555"},"system":"You are Claude Code","messages":[{"role":"user","content":"hi"}]}"#
        let info = RequestBodyParser.parse(Data(body.utf8), headers: [])
        XCTAssertEqual(info.model, "kimi-k2.6")
        XCTAssertTrue(info.stream)
        // Claude Code 的 user_id 里只取 session 段
        XCTAssertEqual(info.sessionHint, "s:11111111-2222-3333-4444-555555555555")
        XCTAssertNotNil(info.conversationFingerprint)
    }

    func testParsesOpenAIChatBody() {
        let body = #"{"model":"kimi-k2.6","messages":[{"role":"system","content":"sys"},{"role":"user","content":"hello"}]}"#
        let info = RequestBodyParser.parse(Data(body.utf8), headers: [])
        XCTAssertEqual(info.model, "kimi-k2.6")
        XCTAssertFalse(info.stream)
        XCTAssertNil(info.sessionHint)
        XCTAssertNotNil(info.conversationFingerprint)
    }

    func testConversationFingerprintStaysStableAcrossTurns() {
        func fingerprint(_ turns: String, system: String = "sys") -> String? {
            RequestBodyParser.parse(Data(#"{"model":"m","messages":[{"role":"system","content":"\#(system)"},\#(turns)]}"#.utf8),
                                    headers: []).conversationFingerprint
        }
        let first = fingerprint(#"{"role":"user","content":"first question"}"#)
        let later = fingerprint(#"{"role":"user","content":"first question"},{"role":"assistant","content":"answer"},{"role":"user","content":"follow-up"}"#)
        XCTAssertEqual(first, later, "后续轮次不应改变会话键")
        XCTAssertNotEqual(first, fingerprint(#"{"role":"user","content":"another question"}"#))
        XCTAssertNotEqual(first, fingerprint(#"{"role":"user","content":"first question"}"#, system: "other system"))
    }

    func testSessionHintFromHeadersAndCacheKey() {
        let body = Data(#"{"model":"gpt","input":"hi","prompt_cache_key":"conv-42"}"#.utf8)
        let fromHeader = RequestBodyParser.parse(body, headers: [("x-session-id", "sess-1")])
        XCTAssertEqual(fromHeader.sessionHint, "h:sess-1")
        let fromBody = RequestBodyParser.parse(body, headers: [])
        XCTAssertEqual(fromBody.sessionHint, "c:conv-42")
    }

    func testEmptyOrInvalidBody() {
        let empty = RequestBodyParser.parse(Data(), headers: [])
        XCTAssertNil(empty.model)
        XCTAssertNil(empty.sessionHint)
        XCTAssertNil(empty.conversationFingerprint)
        let broken = RequestBodyParser.parse(Data("not json".utf8), headers: [])
        XCTAssertNil(broken.model)
    }

    // MARK: 按模型寻址的端点

    func testModelAddressedEndpointsAreMatchedExactly() {
        for path in ["/v1/messages", "/chat/completions", "/completions", "/responses", "/embeddings",
                     "/images/generations", "/image/generate"] {
            XCTAssertTrue(RouteResolver.isModelAddressed(path), path)
        }
        // 多了一截、不是推理端点、或者只是模型管理的，都不算
        for path in ["/chat/completions/chat/completions", "/models", "/models/some-model", "/foo", "/",
                     "/v1/messages/count_tokens", ""] {
            XCTAssertFalse(RouteResolver.isModelAddressed(path), path)
        }
        // 经入口路由转换后的上游路径
        for entry in ["/v1/chat/completions", "/ark/openai/v1/chat/completions", "/venice/chat/completions",
                      "/v1/messages", "/ark/anthropic/v1/messages", "/v1/responses"] {
            let route = RouteResolver.resolve(path: entry)!
            XCTAssertTrue(RouteResolver.isModelAddressed(route.upstreamPath), entry)
        }
    }
}
