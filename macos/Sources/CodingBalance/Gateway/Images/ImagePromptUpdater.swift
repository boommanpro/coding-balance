import Foundation

// MARK: - 提示词库的更新
//
// 从各个开源仓库取文件、解析成案例、下载缩略图、落盘，都在后台跑；进度随时可以查，同一时间只跑一个。
// 取回来的都是不可信内容：文字只按结构解析（见 ImagePromptSources），图片只经系统的图片解码器缩成缩略图，
// 原样留盘的只有点开看的那一张原图，而且只按图片的类型、带 nosniff 发回去

/// 应用里导入的那一份提示词库的落盘位置：数据目录下的 image-prompt-library/
struct ImagePromptLibraryStore {
    let directory: URL

    var file: URL { directory.appendingPathComponent("library.json") }
    var thumbs: URL { directory.appendingPathComponent("thumbs", isDirectory: true) }
    var originals: URL { directory.appendingPathComponent("originals", isDirectory: true) }

    func load() -> ImagePromptLibrary? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        return try? JSONDecoder().decode(ImagePromptLibrary.self, from: data)
    }

    func save(_ library: ImagePromptLibrary) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(library).write(to: file, options: .atomic)
    }
}

final class ImagePromptUpdater: @unchecked Sendable {
    typealias Fetcher = @Sendable (URL) async throws -> Data

    enum Failure: Error, LocalizedError {
        case empty
        case http(Int)
        case tooLarge(Int)
        case badURL
        case originalUnavailable
        case promptNotFound
        case alreadyRunning

        var errorDescription: String? {
            switch self {
            case .empty: return "没有取到内容"
            case .http(let status): return "对方返回了 HTTP \(status)"
            case .tooLarge(let bytes): return "文件太大（\(bytes / 1_048_576) MB），不取"
            case .badURL: return "地址不合法"
            case .originalUnavailable: return "这一条的原图取不回来"
            case .promptNotFound: return "提示词不存在"
            case .alreadyRunning: return "已经在更新了"
            }
        }
    }

    struct SourceProgress: Codable, Equatable {
        var id: String
        var name: String
        /// waiting | running | done | failed
        var status: String
        var count: Int? = nil
        var added: Int? = nil
        var updated: Int? = nil
        /// 与前面的来源重复、没有收录的条数
        var duplicates: Int? = nil
        var note: String? = nil
    }

    struct Summary: Codable, Equatable {
        var total: Int
        var added: Int
        var updated: Int
        var seconds: Int
        var failedSources: [String]
        /// 这一轮没下载到的缩略图张数：到了时限没轮到，或者网络没取到。下次更新时补上
        var missingThumbs: Int? = nil
        /// 来源那边的图已经没了或不是图片（404、403、取回来的不是图）。换网络也没用；下次更新还会再试，万一来源修好了
        var unavailableThumbs: Int? = nil
    }

    struct Status: Codable, Equatable {
        var running: Bool
        var step: String
        var percent: Int
        var sources: [SourceProgress]
        var result: Summary?
        var error: String?
        var startedAt: String?
        var finishedAt: String?
    }

    static let idle = Status(running: false, step: "", percent: 0, sources: [], result: nil, error: nil, startedAt: nil, finishedAt: nil)

    /// 文本文件（README、JSON）的上限
    static let textLimit = 24 * 1_048_576
    /// 单张图片的上限
    static let imageLimit = 40 * 1_048_576
    /// 同时下载几张
    static let width = 8
    /// 下载缩略图最多花这么久：到点就不再开始新的，没下载到的下次更新时补上。
    /// 有的网络直连 GitHub 时个别连接会一直不出数据，不限时的话一次更新能拖上一个钟头
    static let downloadBudget: TimeInterval = 20 * 60
    /// 缩略图的解码在这里做：是同步的活，放在系统的大队列上，不占异步任务的线程
    static let decodeQueue = DispatchQueue(label: "codingbalance.prompt-thumbs", qos: .utility, attributes: .concurrent)

    private let lock = NSLock()
    private var state = ImagePromptUpdater.idle
    private let fetcher: Fetcher
    private let downloadBudget: TimeInterval
    /// 记进应用日志：一次更新下来有缩略图没下载到时，写上是哪几张、为什么
    typealias Log = @Sendable (String) -> Void
    private let log: Log
    /// 更新成功、新库已经落盘后调用
    var onFinished: (@Sendable (ImagePromptLibrary) -> Void)?

    init(fetcher: Fetcher? = nil, proxyURL: String? = nil, downloadBudget: TimeInterval = ImagePromptUpdater.downloadBudget,
         log: @escaping Log = { _ in }) {
        self.downloadBudget = downloadBudget
        self.log = log
        if let fetcher {
            self.fetcher = fetcher
        } else {
            let configuration = URLSessionConfiguration.ephemeral
            // GitHub 与图床对没有 User-Agent 的请求不友好
            configuration.httpAdditionalHeaders = ["User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"]
            configuration.httpMaximumConnectionsPerHost = Self.width
            // 连接一直不出数据时早点放手：这一张下次再取，别占着位置
            configuration.timeoutIntervalForRequest = 30
            configuration.timeoutIntervalForResource = 180
            configuration.urlCache = nil
            configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
            NetworkProxy.apply(proxyURL, to: configuration)
            let session = URLSession(configuration: configuration)
            self.fetcher = { url in
                let (data, response) = try await session.data(for: URLRequest(url: url))
                if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) { throw Failure.http(http.statusCode) }
                return data
            }
        }
    }

    func status() -> Status {
        lock.lock()
        defer { lock.unlock() }
        return state
    }

    /// 开始一次更新。已经在跑时什么都不做，把当前的进度回出去
    @discardableResult
    func start(bundled: ImagePromptLibrary, previous: ImagePromptLibrary?, directory: URL) -> Status {
        lock.lock()
        defer { lock.unlock() }
        guard !state.running else { return state }
        state = Status(running: true, step: "正在连接各个来源…", percent: 0,
                       sources: PromptSourceDefinition.all.map { SourceProgress(id: $0.id, name: $0.name, status: "waiting") },
                       result: nil, error: nil, startedAt: Self.timestamp(Date()), finishedAt: nil)
        Task.detached(priority: .utility) { [self] in
            await run(bundled: bundled, previous: previous, directory: directory)
        }
        return state
    }

    /// 取一条的原图：先看以前取回来没有，没有就去来源取，存下来给站内地址。取不回来时给出原因
    func original(for item: ImagePrompt, directory: URL) async -> Result<(url: String, width: Int, height: Int), Error> {
        let originals = ImagePromptLibraryStore(directory: directory).originals
        try? FileManager.default.createDirectory(at: originals, withIntermediateDirectories: true)
        if let name = (try? FileManager.default.contentsOfDirectory(atPath: originals.path))?
            .first(where: { ($0 as NSString).deletingPathExtension == item.id }),
           let size = ImagePromptThumbnails.size(at: originals.appendingPathComponent(name)) {
            return .success((ImagePromptLibraryBuilder.originalsPrefix + name, size.width, size.height))
        }
        for candidate in originalCandidates(for: item) {
            guard let url = URL(string: candidate),
                  let data = try? await fetcher(url), !data.isEmpty, data.count <= Self.imageLimit,
                  let ext = ImagePromptThumbnails.fileExtension(of: data), let size = ImagePromptThumbnails.size(of: data),
                  // 只收不太大的：看图用不着，也免得一张图占满内存
                  size.width <= ImagePromptThumbnails.maxSide, size.height <= ImagePromptThumbnails.maxSide else { continue }
            let name = item.id + "." + ext
            guard (try? data.write(to: originals.appendingPathComponent(name), options: .atomic)) != nil else {
                return .failure(Failure.originalUnavailable)
            }
            return .success((ImagePromptLibraryBuilder.originalsPrefix + name, size.width, size.height))
        }
        return .failure(Failure.originalUnavailable)
    }

    // MARK: 内部

    private static func timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    private func update(_ change: (inout Status) -> Void) {
        lock.lock()
        change(&state)
        lock.unlock()
    }

    /// 一条提示词可能的原图地址。随应用打包的案例没有记下地址：它的缩略图是照着仓库里 data/images 下的图做的，按文件名去找
    private func originalCandidates(for item: ImagePrompt) -> [String] {
        if let original = item.original, !original.isEmpty { return [original] }
        guard item.source == "awesome", let image = item.image, image.hasPrefix("/thumbs/") else { return [] }
        let stem = ((image as NSString).lastPathComponent as NSString).deletingPathExtension
        let base = PromptSourceDefinition.all.first { $0.id == "awesome" }?.raw ?? ""
        return ["jpg", "png"].map { "\(base)/data/images/\(stem).\($0)" }
    }

    private func fetch(_ url: URL, limit: Int) async throws -> Data {
        let data = try await fetcher(url)
        guard !data.isEmpty else { throw Failure.empty }
        guard data.count <= limit else { throw Failure.tooLarge(data.count) }
        return data
    }

    /// 取一个来源的文件并解析。第一个文件取不到才算这个来源失败；其余的（英文版 README）取不到就当没有
    private func read(_ definition: PromptSourceDefinition) async -> Result<ImportedPromptSource, Error> {
        var files: [Data] = []
        for (index, path) in definition.files.enumerated() {
            guard let url = URL(string: definition.raw + "/" + path) else { return .failure(Failure.badURL) }
            do {
                files.append(try await fetch(url, limit: Self.textLimit))
            } catch {
                if index == 0 { return .failure(error) }
                files.append(Data())
            }
        }
        do {
            return .success(try ImagePromptLibraryBuilder.parse(definition, files: files))
        } catch {
            return .failure(error)
        }
    }

    private func run(bundled: ImagePromptLibrary, previous: ImagePromptLibrary?, directory: URL) async {
        // 时间按开机后的运行时长算：Mac 中途睡了不算在下载时限里，醒来接着下载
        let started = ProcessInfo.processInfo.systemUptime
        let definitions = PromptSourceDefinition.all
        var results: [(definition: PromptSourceDefinition, result: Result<ImportedPromptSource, Error>)] = []
        for (index, definition) in definitions.enumerated() {
            update { $0.sources[index].status = "running"; $0.step = "正在读取 \(definition.name)…" }
            let result = await read(definition)
            results.append((definition, result))
            var failed = false
            if case .failure = result { failed = true }
            update { state in
                state.sources[index].status = failed ? "failed" : "done"
                state.percent = 5 + Int(25 * Double(index + 1) / Double(definitions.count))
            }
        }

        let store = ImagePromptLibraryStore(directory: directory)
        try? FileManager.default.createDirectory(at: store.thumbs, withIntermediateDirectories: true)
        let plan = ImagePromptLibraryBuilder.plan(previous: previous, bundled: bundled, thumbsDirectory: store.thumbs, results: results)
        update { state in
            for report in plan.reports {
                guard let index = state.sources.firstIndex(where: { $0.id == report.id }) else { continue }
                state.sources[index].count = report.count
                state.sources[index].added = report.added
                state.sources[index].updated = report.updated
                state.sources[index].duplicates = report.duplicates
                if report.failed { state.sources[index].note = report.note }
            }
        }

        // 下载缩略图：没下载到的再试一轮；到下载时限就不再开始新的，剩下的留给下次更新
        let total = plan.downloads.count
        update { $0.step = total == 0 ? "正在整理…" : "正在下载 \(total) 张缩略图…" }
        let deadline = ProcessInfo.processInfo.systemUptime + downloadBudget
        var done = 0
        var missing: [(id: String, url: String, problem: Problem)] = plan.downloads.map { ($0.id, $0.url, Problem(reason: "到了下载时限，没轮到它")) }
        for round in 0..<2 where !missing.isEmpty {
            if round > 0 { update { $0.step = "正在重试没下载到的 \(missing.count) 张…" } }
            missing = await download(missing.map { (id: $0.id, url: $0.url) }, to: store.thumbs, deadline: deadline) { count in
                done += count
                let finished = done
                update { state in
                    state.step = "正在下载缩略图 \(finished) / \(total)…"
                    state.percent = 30 + Int(65 * Double(finished) / Double(total))
                }
            }
            if ProcessInfo.processInfo.systemUptime >= deadline { break }
        }

        let finished = ImagePromptLibraryBuilder.finish(plan, thumbsDirectory: store.thumbs)
        do {
            try store.save(finished.library)
        } catch {
            update { state in
                state.running = false
                state.step = "没有写入磁盘"
                state.error = "提示词库写不进数据目录：\(error.localizedDescription)"
                state.finishedAt = Self.timestamp(Date())
            }
            return
        }
        if !missing.isEmpty {
            // 只写前几张：断网时一次能剩几百张
            let examples = missing.prefix(5).map { "\($0.id)（\($0.problem.reason)）" }.joined(separator: "、")
            log("提示词库有 \(missing.count) 张缩略图没下载到：\(examples)\(missing.count > 5 ? " 等" : "")")
        }
        let failed = plan.reports.filter(\.failed).map(\.name)
        let unavailable = missing.filter(\.problem.unavailable).count
        let retry = missing.count - unavailable
        update { state in
            state.running = false
            state.percent = 100
            var step = failed.isEmpty ? "更新完成" : "更新完成，\(failed.count) 个来源没取到"
            // 没取到的分两种说：下次会补上的，和来源那边的图已经没了的
            if retry > 0 { step += "，\(retry) 张缩略图没下载到（下次更新时补上）" }
            if unavailable > 0 { step += "，\(unavailable) 张预览图在来源处已经打不开" }
            state.step = step
            state.result = Summary(total: finished.library.items.count, added: finished.added, updated: finished.updated,
                                   seconds: Int(ProcessInfo.processInfo.systemUptime - started), failedSources: failed,
                                   missingThumbs: retry, unavailableThumbs: unavailable)
            state.finishedAt = Self.timestamp(Date())
        }
        onFinished?(finished.library)
    }

    /// 逐张下载并缩成缩略图，同时最多 width 张。解码放在系统的队列上做，不占异步任务的线程。
    /// 一张失败不影响其余的；过了 deadline（开机后的运行时长）就不再开始新的。返回没下载到的和原因（包括没来得及开始的），每完成一张调一次 progress
    private func download(_ items: [(id: String, url: String)], to thumbs: URL, deadline: TimeInterval,
                          progress: (Int) -> Void) async -> [(id: String, url: String, problem: Problem)] {
        var next = 0
        var failed: [(id: String, url: String, problem: Problem)] = []
        await withTaskGroup(of: (id: String, url: String, problem: Problem?).self) { group in
            func add() {
                guard next < items.count, ProcessInfo.processInfo.systemUptime < deadline else { return }
                let item = items[next]
                next += 1
                group.addTask { [self] in (item.id, item.url, await thumbnail(item, to: thumbs)) }
            }
            for _ in 0..<Self.width { add() }
            for await (id, url, problem) in group {
                if let problem { failed.append((id, url, problem)) }
                progress(1)
                add()
            }
        }
        failed.append(contentsOf: items[next...].map { ($0.id, $0.url, Problem(reason: "到了下载时限，没轮到它")) })
        return failed
    }

    /// 一张没下载到的原因。unavailable 为真的是来源那边的图没了、不让取，或者根本不是图片：换网络、等下次都一样
    private struct Problem: Sendable {
        var reason: String
        var unavailable = false

        static func http(_ status: Int) -> Problem {
            Problem(reason: Failure.http(status).errorDescription ?? "HTTP \(status)", unavailable: Self.gone.contains(status))
        }

        static let notImage = Problem(reason: "取回来的不是能用的图片（或者太大）", unavailable: true)

        /// 图已经不在了、或者不对外打开的状态码
        private static let gone: Set<Int> = [403, 404, 410]
    }

    /// 取一张图、做成缩略图写进 thumbs；没写成时说明是哪一步、为什么
    private func thumbnail(_ item: (id: String, url: String), to thumbs: URL) async -> Problem? {
        guard let url = URL(string: item.url) else { return Problem(reason: Failure.badURL.errorDescription ?? "地址不合法", unavailable: true) }
        do {
            let data = try await fetch(url, limit: Self.imageLimit)
            return await Self.decodeQueue.async { () -> Problem? in
                guard let thumb = ImagePromptThumbnails.make(from: data) else { return .notImage }
                do {
                    try thumb.write(to: thumbs.appendingPathComponent(item.id + ".jpg"), options: .atomic)
                    return nil
                } catch {
                    return Problem(reason: "缩略图写不进磁盘：\(error.localizedDescription)")
                }
            }
        } catch Failure.http(let status) {
            return .http(status)
        } catch {
            return Problem(reason: error.localizedDescription)
        }
    }
}

private extension DispatchQueue {
    /// 在这个队列上跑一段同步的活，等它做完
    func async<T>(_ work: @Sendable @escaping () -> T) async -> T {
        await withCheckedContinuation { continuation in
            async(group: nil, execute: { continuation.resume(returning: work()) })
        }
    }
}
