import Foundation

// MARK: - 头过滤

enum ForwardRules {
    /// 逐跳头：只对单条连接有意义，不转发
    private static let hopByHop: Set<String> = [
        "connection", "keep-alive", "proxy-authenticate", "proxy-authorization",
        "te", "trailer", "transfer-encoding", "upgrade",
    ]
    /// 请求侧另外不转发的头：由 URLSession 重新生成，或属于客户端与网关之间的事
    private static let droppedRequest: Set<String> = [
        "host", "content-length", "accept-encoding", "expect", "origin", "authorization", "x-api-key",
    ]
    /// 响应侧不转发的头：长度与编码由网关重新表达；Cookie 与网关无关
    private static let droppedResponse: Set<String> = ["content-length", "content-encoding", "set-cookie"]

    static func forwardsRequestHeader(_ name: String, connectionTokens: Set<String>) -> Bool {
        let lower = name.lowercased()
        return !hopByHop.contains(lower) && !droppedRequest.contains(lower) && !connectionTokens.contains(lower)
    }

    static func responseHeaders(_ response: HTTPURLResponse, connectionTokens: Set<String>) -> [(String, String)] {
        var seen = Set<String>()
        var result: [(String, String)] = []
        for (rawName, rawValue) in response.allHeaderFields {
            guard let name = rawName as? String, let value = rawValue as? String else { continue }
            let lower = name.lowercased()
            guard !hopByHop.contains(lower), !droppedResponse.contains(lower), !connectionTokens.contains(lower) else { continue }
            guard !seen.contains(lower) else { continue }
            seen.insert(lower)
            result.append((name, value))
        }
        return result
    }
}

// MARK: - 上游会话

enum UpstreamSession {
    /// 按供应商各建一个会话；Venice 走用户配置的网络代理
    static func make(proxyURL: String?, delegate: URLSessionDelegate) -> URLSession {
        let config = URLSessionConfiguration.default
        // 等待上游数据的空闲超时：非流式请求要等整段生成完才有响应，给足时间
        config.timeoutIntervalForRequest = 600
        config.timeoutIntervalForResource = 3600
        config.httpMaximumConnectionsPerHost = 32
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.waitsForConnectivity = false
        NetworkProxy.apply(proxyURL, to: config)
        return URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    }
}

// MARK: - 上游响应流

/// 上游响应事件：先给出响应头，再按到达顺序给出数据块
enum UpstreamEvent {
    case head(HTTPURLResponse)
    case body(Data)
}

/// 一次上游请求的响应流。数据块按到达顺序交给转发循环，转发循环 awaits 写回客户端，形成背压
final class UpstreamStream: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: AsyncThrowingStream<UpstreamEvent, Error>.Continuation?
    private var task: URLSessionDataTask?
    private var finished = false

    func events(for request: URLRequest, session: URLSession, delegate: UpstreamSessionDelegate) -> AsyncThrowingStream<UpstreamEvent, Error> {
        AsyncThrowingStream { continuation in
            self.lock.lock()
            let task = session.dataTask(with: request)
            self.task = task
            self.continuation = continuation
            delegate.register(self, for: task)
            // 消费方取消或放弃（比如客户端断开）时立刻取消上游请求，省额度
            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                self.lock.lock()
                let task = self.task
                self.lock.unlock()
                task?.cancel()
            }
            self.lock.unlock()
            task.resume()
        }
    }

    fileprivate func yield(_ event: UpstreamEvent) {
        lock.lock()
        let continuation = self.continuation
        lock.unlock()
        continuation?.yield(event)
    }

    fileprivate func finish(_ error: Error?) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        if let error {
            continuation?.finish(throwing: error)
        } else {
            continuation?.finish()
        }
    }

    /// 转发循环因别的原因退出时调用：取消上游并结束流
    func cancel() {
        lock.lock()
        let task = self.task
        lock.unlock()
        task?.cancel()
        finish(CancellationError())
    }
}

/// 所有上游请求共用的 URLSession 代理：按任务把回调分发给各自的响应流
final class UpstreamSessionDelegate: NSObject, URLSessionDataDelegate {
    private let lock = NSLock()
    private var streams: [Int: UpstreamStream] = [:]

    func register(_ stream: UpstreamStream, for task: URLSessionDataTask) {
        lock.lock()
        streams[task.taskIdentifier] = stream
        lock.unlock()
    }

    private func lookup(_ task: URLSessionTask) -> UpstreamStream? {
        lock.lock()
        defer { lock.unlock() }
        return streams[task.taskIdentifier]
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        completionHandler(.allow)
        guard let stream = lookup(dataTask) else { return }
        if let http = response as? HTTPURLResponse {
            stream.yield(.head(http))
        } else {
            stream.finish(URLError(.badServerResponse))
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lookup(dataTask)?.yield(.body(data))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let stream = streams.removeValue(forKey: task.taskIdentifier)
        lock.unlock()
        stream?.finish(error)
    }
}

// MARK: - 用量抽取

/// 旁路统计响应里的 token 用量，不阻塞转发。
///
/// 只保留响应的开头和结尾：Anthropic 的输入用量在第一个事件里，输出用量在最后一个事件里；
/// 非流式 JSON 的 usage 在结尾。
struct UsageExtractor {
    /// 用量字段的解释方式。两种协议都有 input_tokens，但 Anthropic 的不含缓存部分
    enum Style {
        case anthropic
        case openAI
    }

    private let style: Style
    private let isEventStream: Bool
    private let isJSON: Bool
    private var head = Data()
    private var tailChunks: [Data] = []
    private var tailSize = 0

    private static let headCap = 32 * 1024
    private static let tailCap = 64 * 1024

    private var tail: Data { tailChunks.reduce(into: Data()) { $0.append($1) } }

    init(contentType: String?, style: Style) {
        let type = contentType?.lowercased() ?? ""
        self.style = style
        isEventStream = type.contains("text/event-stream")
        // 上游偶尔不带 Content-Type，也按 JSON 试一次
        isJSON = type.contains("json") || type.isEmpty
    }

    mutating func feed(_ data: Data) {
        if head.count < Self.headCap {
            head.append(data.prefix(Self.headCap - head.count))
        }
        tailChunks.append(data)
        tailSize += data.count
        while tailSize > Self.tailCap, !tailChunks.isEmpty {
            let first = tailChunks[0]
            let overflow = tailSize - Self.tailCap
            if first.count <= overflow {
                tailChunks.removeFirst()
                tailSize -= first.count
            } else {
                tailChunks[0] = first.dropFirst(overflow)
                tailSize -= overflow
            }
        }
    }

    func finish() -> TokenUsage? {
        guard isEventStream || isJSON else { return nil }
        let text = String(decoding: head + tail, as: UTF8.self)
        var input: Int?
        var cached: Int?
        var output: Int?
        // 同一字段多次出现时取后出现的值：流式里是最终值
        for usage in Self.usageObjects(in: text) {
            switch style {
            case .anthropic:
                if let value = usage["input_tokens"] as? Int {
                    input = value + (usage["cache_read_input_tokens"] as? Int ?? 0)
                        + (usage["cache_creation_input_tokens"] as? Int ?? 0)
                }
                if let value = usage["cache_read_input_tokens"] as? Int { cached = value }
                if let value = usage["output_tokens"] as? Int { output = value }
            case .openAI:
                if let value = usage["prompt_tokens"] as? Int {
                    input = value
                    cached = (usage["prompt_tokens_details"] as? [String: Any])?["cached_tokens"] as? Int
                } else if let value = usage["input_tokens"] as? Int {
                    // Responses API
                    input = value
                    cached = (usage["input_tokens_details"] as? [String: Any])?["cached_tokens"] as? Int
                }
                if let value = usage["completion_tokens"] as? Int {
                    output = value
                } else if let value = usage["output_tokens"] as? Int {
                    output = value
                }
            }
        }
        guard let input else { return nil }
        return TokenUsage(input: input, cached: cached ?? 0, output: output ?? 0)
    }

    /// 找出文本里所有 "usage": {…} 对象
    private static func usageObjects(in text: String) -> [[String: Any]] {
        var result: [[String: Any]] = []
        var searchStart = text.startIndex
        while let key = text.range(of: "\"usage\"", range: searchStart..<text.endIndex) {
            var index = key.upperBound
            while index < text.endIndex, [":", " ", "\n", "\r", "\t"].contains(text[index]) {
                index = text.index(after: index)
            }
            guard index < text.endIndex, text[index] == "{", let end = objectEnd(in: text, from: index) else {
                searchStart = key.upperBound
                continue
            }
            if let object = try? JSONSerialization.jsonObject(with: Data(text[index..<end].utf8)) as? [String: Any] {
                result.append(object)
            }
            searchStart = end
        }
        return result
    }

    /// 从 `{` 开始找到配对的 `}` 之后的位置，跳过字符串里的花括号
    private static func objectEnd(in text: String, from start: String.Index) -> String.Index? {
        var depth = 0
        var inString = false
        var escaped = false
        var index = start
        while index < text.endIndex {
            let character = text[index]
            if inString {
                if escaped {
                    escaped = false
                } else if character == "\\" {
                    escaped = true
                } else if character == "\"" {
                    inString = false
                }
            } else if character == "\"" {
                inString = true
            } else if character == "{" {
                depth += 1
            } else if character == "}" {
                depth -= 1
                if depth == 0 { return text.index(after: index) }
            }
            index = text.index(after: index)
        }
        return nil
    }
}
