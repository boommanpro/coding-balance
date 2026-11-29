import Foundation
import Network

// MARK: - 请求

struct HTTPRequestHead {
    let method: String
    /// 原始请求目标：路径，可带查询串
    let target: String
    /// "HTTP/1.1" 或 "HTTP/1.0"
    let version: String
    let headers: [(name: String, value: String)]

    var path: String {
        guard let mark = target.firstIndex(of: "?") else { return target }
        return String(target[..<mark])
    }

    var query: String? {
        guard let mark = target.firstIndex(of: "?") else { return nil }
        return String(target[target.index(after: mark)...])
    }

    /// 头名不区分大小写，取第一个同名头的值
    func header(_ name: String) -> String? {
        headers.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    /// Connection 头里列出的头名（小写）
    var connectionTokens: Set<String> {
        Set((header("Connection") ?? "").lowercased()
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty })
    }

    var keepAlive: Bool {
        let tokens = connectionTokens
        return version == "HTTP/1.0" ? tokens.contains("keep-alive") : !tokens.contains("close")
    }

    var contentLength: Int? {
        header("Content-Length").flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
    }

    var isChunked: Bool {
        (header("Transfer-Encoding") ?? "").lowercased().contains("chunked")
    }

    var expectsContinue: Bool {
        (header("Expect") ?? "").lowercased().contains("100-continue")
    }
}

struct HTTPRequest {
    let head: HTTPRequestHead
    let body: Data
}

enum HTTPServerError: Error, Equatable {
    case headTooLarge
    case bodyTooLarge
    case malformed(String)
    /// 暂不支持的请求形态，如分块请求体
    case unsupported(String)
    case timeout
    case closed
}

enum HTTPLimits {
    static let requestHead = 32 * 1024
    static let requestBody = 32 * 1024 * 1024
}

// MARK: - 解析

enum HTTPParser {
    private static let headTerminator = Data("\r\n\r\n".utf8)

    /// 请求头结束位置：`\r\n\r\n` 之后第一个字节的下标
    static func headEnd(in buffer: Data) -> Int? {
        buffer.range(of: headTerminator)?.upperBound
    }

    static func parseRequestHead(_ data: Data) throws -> HTTPRequestHead {
        guard let text = String(data: data, encoding: .isoLatin1) else {
            throw HTTPServerError.malformed("请求头不是文本")
        }
        var lines = text.components(separatedBy: "\r\n")
        if lines.count == 1 { lines = text.components(separatedBy: "\n") }   // 容忍单独的 \n
        let requestLine = lines[0].split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false)
        guard requestLine.count == 3 else { throw HTTPServerError.malformed("请求行格式错误") }
        let method = String(requestLine[0])
        let target = String(requestLine[1])
        let version = String(requestLine[2])
        guard method.range(of: "^[A-Z]+$", options: .regularExpression) != nil, target.hasPrefix("/") else {
            throw HTTPServerError.malformed("请求行格式错误")
        }
        guard version == "HTTP/1.1" || version == "HTTP/1.0" else {
            throw HTTPServerError.unsupported("只支持 HTTP/1.0 与 HTTP/1.1")
        }

        var headers: [(name: String, value: String)] = []
        for line in lines.dropFirst() {
            guard !line.isEmpty else { continue }
            guard let colon = line.firstIndex(of: ":") else { throw HTTPServerError.malformed("请求头格式错误") }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { throw HTTPServerError.malformed("请求头格式错误") }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers.append((name, value))
        }
        return HTTPRequestHead(method: method, target: target, version: version, headers: headers)
    }
}

// MARK: - 状态码

enum HTTPStatus {
    static func reason(_ code: Int) -> String {
        switch code {
        case 100: return "Continue"
        case 200: return "OK"
        case 201: return "Created"
        case 204: return "No Content"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 408: return "Request Timeout"
        case 411: return "Length Required"
        case 413: return "Content Too Large"
        case 429: return "Too Many Requests"
        case 431: return "Request Header Fields Too Large"
        case 500: return "Internal Server Error"
        case 502: return "Bad Gateway"
        case 503: return "Service Unavailable"
        case 504: return "Gateway Timeout"
        default: return (200..<300).contains(code) ? "OK" : "Error"
        }
    }

    /// 由写出器统一控制、调用方不能自行设置的头
    static let controlHeaders: Set<String> = ["connection", "content-length", "transfer-encoding", "keep-alive"]
}

// MARK: - 响应写出

/// 响应写出器。由处理该请求的任务串行调用
final class HTTPResponseWriter: @unchecked Sendable {
    /// 响应体的长度告知方式
    enum Framing {
        /// 长度已知：写 Content-Length
        case contentLength(Int)
        /// 长度未知或边收边发：分块传输
        case chunked
        /// 发完就断开连接（HTTP/1.0 客户端的流式响应）
        case closeDelimited
    }

    private enum State { case idle, streaming(Framing), finished, aborted }

    private let peer: ClientPeer
    private let requestKeepAlive: Bool
    private var state = State.idle
    private var bodyBytes = 0

    /// 响应头是否已经发给客户端。发出之后不能再改状态码，也不能再转移账户
    var headSent: Bool {
        if case .streaming = state { return true }
        return false
    }

    var bodyBytesSent: Int { bodyBytes }

    /// 响应是否完整写出且可以继续复用连接
    var canReuseConnection: Bool {
        switch state {
        case .finished: return true
        default: return false
        }
    }

    init(peer: ClientPeer, requestKeepAlive: Bool) {
        self.peer = peer
        self.requestKeepAlive = requestKeepAlive
    }

    func respond(status: Int, headers: [(String, String)], framing: Framing) async throws {
        guard case .idle = state else { throw HTTPServerError.malformed("响应已经开始") }
        let keepAlive: Bool
        switch framing {
        case .closeDelimited: keepAlive = false
        default: keepAlive = requestKeepAlive
        }
        var lines = ["HTTP/1.1 \(status) \(HTTPStatus.reason(status))"]
        for (name, value) in headers where !HTTPStatus.controlHeaders.contains(name.lowercased()) {
            lines.append("\(name): \(value)")
        }
        lines.append("Connection: \(keepAlive ? "keep-alive" : "close")")
        switch framing {
        case .contentLength(let length): lines.append("Content-Length: \(length)")
        case .chunked: lines.append("Transfer-Encoding: chunked")
        case .closeDelimited: break
        }
        try await peer.write(Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8))
        state = .streaming(framing)
    }

    func write(_ data: Data) async throws {
        guard case .streaming(let framing) = state, !data.isEmpty else { return }
        switch framing {
        case .chunked:
            var chunk = Data((String(data.count, radix: 16) + "\r\n").utf8)
            chunk.append(data)
            chunk.append(Data("\r\n".utf8))
            try await peer.write(chunk)
        case .contentLength, .closeDelimited:
            try await peer.write(data)
        }
        bodyBytes += data.count
    }

    func finish() async throws {
        if case .streaming(.chunked) = state {
            try await peer.write(Data("0\r\n\r\n".utf8))
        }
        state = .finished
    }

    /// 中断连接：响应已开始但无法完整写出
    func abort() {
        state = .aborted
        peer.cancel()
    }
}

// MARK: - 客户端连接

/// 客户端连接。可变状态只在 queue 上访问
final class ClientPeer: @unchecked Sendable {
    fileprivate enum Event { case data(Data), end }

    /// 一个等待事件的调用方。continuation 只恢复一次，由 queue 上的逻辑保证
    private final class Waiter: @unchecked Sendable {
        var continuation: CheckedContinuation<Event, Error>?
        var cancelled = false
    }

    private let connection: NWConnection
    private let queue: DispatchQueue
    /// 处理请求期间收到的多余字节，留给下一个请求
    private var stash = Data()
    /// 已到达但还没被取走的事件
    private var pending: [Event] = []
    private var waiters: [Waiter] = []
    private var receiving = false
    private var ended = false

    init(connection: NWConnection, queue: DispatchQueue) {
        self.connection = connection
        self.queue = queue
    }

    /// 取下一个事件。对端关闭连接时返回 .end；任务被取消时抛出 CancellationError
    fileprivate func next() async throws -> Event {
        try Task.checkCancellation()
        let waiter = Waiter()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Event, Error>) in
                queue.async { [self] in
                    waiter.continuation = continuation
                    // 取消可能先于注册到达
                    if waiter.cancelled {
                        waiter.continuation = nil
                        continuation.resume(throwing: CancellationError())
                    } else if let event = pending.first {
                        pending.removeFirst()
                        waiter.continuation = nil
                        continuation.resume(returning: event)
                    } else if ended {
                        waiter.continuation = nil
                        continuation.resume(returning: .end)
                    } else {
                        waiters.append(waiter)
                        receiveIfNeeded()
                    }
                }
            }
        } onCancel: {
            queue.async { [self] in
                waiter.cancelled = true
                guard let continuation = waiter.continuation else { return }
                waiter.continuation = nil
                waiters.removeAll { $0 === waiter }
                continuation.resume(throwing: CancellationError())
            }
        }
    }

    private func receiveIfNeeded() {
        guard !receiving, !ended else { return }
        receiving = true
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            self.receiving = false
            if let data, !data.isEmpty {
                self.deliver(.data(data))
            }
            if isComplete || error != nil {
                self.ended = true
                self.deliver(.end)
                return
            }
            self.receiveIfNeeded()
        }
    }

    private func deliver(_ event: Event) {
        guard let waiter = waiters.first else {
            if case .data = event { pending.append(event) }   // 结束事件不必缓存，ended 已记录
            return
        }
        waiters.removeFirst()
        if let continuation = waiter.continuation {
            waiter.continuation = nil
            continuation.resume(returning: event)
        }
    }

    func write(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            })
        }
    }

    func stash(_ data: Data) {
        queue.async { [self] in stash.append(data) }
    }

    func takeStash() -> Data {
        queue.sync {
            let data = stash
            stash = Data()
            return data
        }
    }

    func cancel() {
        connection.cancel()
    }
}

// MARK: - 单条连接上的请求循环

private final class ConnectionDriver {
    private let peer: ClientPeer
    private let handler: HTTPServer.Handler

    private static let maxRequestsPerConnection = 1000

    init(peer: ClientPeer, handler: @escaping HTTPServer.Handler) {
        self.peer = peer
        self.handler = handler
    }

    func run() async {
        // 无论从哪条路径退出都断开连接。读到对端关闭、空闲超时、回完错误响应这几种情况
        // 都会直接 return；不取消的话 NWConnection 会一直持有套接字，客户端连接池每回收
        // 一条空闲连接就残留一个不关闭的描述符，累积到上限后网关无法再接受连接
        defer { peer.cancel() }
        var served = 0
        var firstRequest = true
        while !Task.isCancelled {
            let request: HTTPRequest
            do {
                request = try await readRequest(first: firstRequest)
            } catch let error as HTTPServerError {
                await reject(error)
                return
            } catch {
                peer.cancel()
                return
            }
            firstRequest = false
            served += 1

            let writer = HTTPResponseWriter(peer: peer, requestKeepAlive: request.head.keepAlive)
            let handlerTask = Task { await handler(request, writer) }
            let clientGone = await runUntilHandlerFinishes(handlerTask)
            if clientGone || !writer.canReuseConnection || !request.head.keepAlive
                || served >= Self.maxRequestsPerConnection {
                peer.cancel()
                return
            }
        }
        peer.cancel()
    }

    /// 处理请求期间持续读取：客户端断开时立刻取消处理器，让上游请求尽快停止。
    /// 返回 true 表示客户端已断开
    private func runUntilHandlerFinishes(_ handlerTask: Task<Bool, Never>) async -> Bool {
        let peer = self.peer
        let clientGone = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                while true {
                    do {
                        switch try await peer.next() {
                        case .data(let data):
                            if !data.isEmpty { peer.stash(data) }
                        case .end:
                            return true
                        }
                    } catch {
                        return false   // 监视任务被取消
                    }
                }
            }
            group.addTask {
                _ = await withTaskCancellationHandler { await handlerTask.value } onCancel: { handlerTask.cancel() }
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            _ = await group.next()
            return first
        }
        if clientGone {
            handlerTask.cancel()
        }
        // 等处理器收尾（取消上游请求、记账）之后再决定连接的去留
        let complete = await handlerTask.value
        return clientGone || !complete
    }

    private func readRequest(first: Bool) async throws -> HTTPRequest {
        var buffer = peer.takeStash()
        var headEnd = HTTPParser.headEnd(in: buffer)
        // 请求头必须在上限内结束：整个头超过上限算过大；头还没结束、缓冲区已经超过上限也算过大。
        // 不能只看缓冲区大小：客户端常把请求头和大请求体一次发来，第一个读就超过上限，但头本身只有几百字节
        func headTooLarge() -> Bool {
            headEnd.map { $0 > HTTPLimits.requestHead } ?? (buffer.count > HTTPLimits.requestHead)
        }
        // 首个请求给短超时，清掉空连接；后续请求等待久一些，减少与客户端保活竞争导致的连接被关
        let idleTimeout: TimeInterval = first ? 30 : 180
        if headTooLarge() { throw HTTPServerError.headTooLarge }
        if headEnd == nil {
            let deadline = Date().addingTimeInterval(idleTimeout)
            while headEnd == nil {
                let remaining = deadline.timeIntervalSinceNow
                guard remaining > 0 else { throw HTTPServerError.timeout }
                switch try await withTimeout(seconds: remaining, { try await self.peer.next() }) {
                case .data(let data): buffer.append(data)
                case .end: throw HTTPServerError.closed
                }
                headEnd = HTTPParser.headEnd(in: buffer)
                if headTooLarge() { throw HTTPServerError.headTooLarge }
            }
        }

        let end = headEnd ?? 0
        let head = try HTTPParser.parseRequestHead(Data(buffer.prefix(end)))
        buffer.removeFirst(end)

        if head.isChunked { throw HTTPServerError.unsupported("暂不支持分块请求体") }
        if head.expectsContinue {
            try await peer.write(Data("HTTP/1.1 100 Continue\r\n\r\n".utf8))
        }
        // 请求体整体读入内存：LLM 请求都是 JSON，这样上游转发与路由解析都简单
        let length = head.contentLength ?? 0
        guard length >= 0 else { throw HTTPServerError.malformed("Content-Length 无效") }
        guard length <= HTTPLimits.requestBody else { throw HTTPServerError.bodyTooLarge }
        if buffer.count < length {
            let deadline = Date().addingTimeInterval(60)
            while buffer.count < length {
                let remaining = deadline.timeIntervalSinceNow
                guard remaining > 0 else { throw HTTPServerError.timeout }
                switch try await withTimeout(seconds: remaining, { try await self.peer.next() }) {
                case .data(let data): buffer.append(data)
                case .end: throw HTTPServerError.closed
                }
            }
        }
        let body = Data(buffer.prefix(length))
        buffer.removeFirst(length)
        if !buffer.isEmpty { peer.stash(buffer) }
        return HTTPRequest(head: head, body: body)
    }

    /// 请求本身有问题时，尽力回一个错误再断开
    private func reject(_ error: HTTPServerError) async {
        let writer = HTTPResponseWriter(peer: peer, requestKeepAlive: false)
        let body: (Int, String)?
        switch error {
        case .headTooLarge: body = (431, "请求头过大")
        case .bodyTooLarge: body = (413, "请求体超过 \(HTTPLimits.requestBody / 1024 / 1024) MB 上限")
        case .unsupported(let what): body = (501, what)
        case .malformed(let what): body = (400, what)
        case .timeout, .closed: body = nil
        }
        guard let (status, message) = body else { return }
        let json = "{\"error\":{\"type\":\"invalid_request_error\",\"message\":\(JSONQuote.escape("Coding Balance 网关：\(message)"))}}"
        try? await writer.respond(status: status, headers: [("Content-Type", "application/json")],
                                  framing: .contentLength(json.utf8.count))
        try? await writer.write(Data(json.utf8))
        try? await writer.finish()
    }
}

/// 给等待加上限：超时抛出 .timeout，并取消里面的操作
func withTimeout<T: Sendable>(seconds: TimeInterval, _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await operation() }
        group.addTask {
            try await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
            throw HTTPServerError.timeout
        }
        guard let first = try await group.next() else { throw HTTPServerError.timeout }
        group.cancelAll()
        return first
    }
}

enum JSONQuote {
    /// 把字符串转成 JSON 字符串字面量（含两侧引号）
    static func escape(_ text: String) -> String {
        guard let data = try? JSONEncoder().encode(text) else { return "\"\"" }
        return String(decoding: data, as: UTF8.self)
    }
}

// MARK: - 服务

/// 只监听回环地址的精简 HTTP/1.1 服务
final class HTTPServer: @unchecked Sendable {
    enum State: Equatable {
        case listening(port: Int)
        case failed(String)
        case stopped
    }

    /// 处理一个请求。返回 true 表示响应完整写出
    typealias Handler = @Sendable (HTTPRequest, HTTPResponseWriter) async -> Bool
    typealias StateHandler = @Sendable (State) -> Void

    private let queue = DispatchQueue(label: "com.codingbalance.gateway.http", qos: .userInitiated)
    private let handler: Handler
    private let maxConnections: Int

    // 以下状态只在 queue 上访问
    private var listener: NWListener?
    private var peers: [ClientPeer] = []
    private var pendingStart: CheckedContinuation<Int, Error>?
    private var onState: StateHandler?

    init(maxConnections: Int = 64, handler: @escaping Handler) {
        self.maxConnections = maxConnections
        self.handler = handler
    }

    /// 开始监听。端口被占用时依次尝试后续端口，返回实际端口
    func start(port: Int, attempts: Int = 20, onState: @escaping StateHandler) async throws -> Int {
        self.onState = onState
        var candidate = port
        for _ in 0..<max(1, attempts) {
            do {
                return try await listen(on: candidate)
            } catch let error as NWError where Self.isAddressInUse(error) {
                candidate += 1
            }
        }
        let message = "端口 \(port) 起连续 \(attempts) 个端口都被占用"
        self.onState?(.failed(message))
        throw HTTPServerError.unsupported(message)
    }

    func stop() {
        queue.async { [self] in
            if let pending = pendingStart {
                pendingStart = nil
                pending.resume(throwing: CancellationError())
            }
            listener?.cancel()
            listener = nil
            let current = peers
            peers.removeAll()
            current.forEach { $0.cancel() }
        }
    }

    static func isAddressInUse(_ error: NWError) -> Bool {
        if case .posix(let code) = error { return code == .EADDRINUSE }
        return false
    }

    // MARK: 内部（queue 上执行）

    private func listen(on port: Int) async throws -> Int {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                guard pendingStart == nil, listener == nil else {
                    continuation.resume(throwing: HTTPServerError.malformed("监听已在进行"))
                    return
                }
                let tcp = NWProtocolTCP.Options()
                tcp.noDelay = true   // 流式响应逐块发出，不合并
                let parameters = NWParameters(tls: nil, tcp: tcp)
                parameters.allowLocalEndpointReuse = true
                // 只绑定回环地址：局域网内的其他设备连不上
                parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1",
                                                                      port: NWEndpoint.Port(rawValue: UInt16(clamping: port))!)
                guard let listener = try? NWListener(using: parameters) else {
                    continuation.resume(throwing: HTTPServerError.unsupported("无法创建监听"))
                    return
                }
                let state = ListenerState()

                listener.stateUpdateHandler = { [weak self] socketState in
                    guard let self else { return }
                    switch socketState {
                    case .ready:
                        state.ready = true
                        state.resumeOnce {
                            self.pendingStart?.resume(returning: port)
                            self.pendingStart = nil
                        }
                        self.onState?(.listening(port: port))
                    case .failed(let error):
                        // 端口被占用由 start() 换端口重试，不算失败
                        state.resumeOnce {
                            self.pendingStart?.resume(throwing: error)
                            self.pendingStart = nil
                        }
                        self.listener = nil
                        if !Self.isAddressInUse(error) {
                            self.onState?(.failed(error.localizedDescription))
                        }
                        listener.cancel()
                    case .cancelled:
                        // 只有曾经就绪过的监听才算「已停止」
                        if state.ready { self.onState?(.stopped) }
                    default:
                        break
                    }
                }
                listener.newConnectionHandler = { [weak self] connection in
                    self?.accept(connection)
                }
                pendingStart = continuation
                self.listener = listener
                listener.start(queue: queue)
            }
        }
    }

    private func accept(_ connection: NWConnection) {
        guard peers.count < maxConnections else {
            connection.cancel()
            return
        }
        connection.start(queue: queue)
        let peer = ClientPeer(connection: connection, queue: queue)
        peers.append(peer)
        let handler = self.handler
        Task.detached(priority: .userInitiated) { [weak self] in
            let driver = ConnectionDriver(peer: peer, handler: handler)
            await driver.run()
            self?.connectionEnded(peer)
        }
    }

    private func connectionEnded(_ peer: ClientPeer) {
        queue.async { [self] in
            peers.removeAll { $0 === peer }
        }
    }
}

/// 监听器的启动状态，保证等待启动的 continuation 只恢复一次
private final class ListenerState {
    var ready = false
    private var resumed = false

    func resumeOnce(_ body: () -> Void) {
        guard !resumed else { return }
        resumed = true
        body()
    }
}
