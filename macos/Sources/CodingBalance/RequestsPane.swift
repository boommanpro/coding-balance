import SwiftUI

// MARK: - 「请求」页：今日概览、筛选、请求列表、选中请求的尝试轨迹

struct RequestsPane: View {
    @EnvironmentObject var gateway: GatewayStore
    @State private var filter: Filter = .all
    /// 空串表示全部；否则为客户端 Key 名称 / 账户名
    @State private var clientFilter = ""
    @State private var accountFilter = ""
    @State private var selection: UUID?

    enum Filter: String, CaseIterable, Identifiable {
        case all = "全部"
        case failed = "失败"
        case failover = "已转移"
        var id: String { rawValue }
    }

    // 固定列宽（表头与行共用，保证对齐）；模型列吃掉剩余宽度
    private let colTime: CGFloat = 74
    private let colClient: CGFloat = 112
    private let colAccount: CGFloat = 80
    private let colStatus: CGFloat = 72
    private let colElapsed: CGFloat = 60
    private let colTokens: CGFloat = 104

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    private var clients: [String] { Array(Set(gateway.requests.map(\.client))).sorted() }
    private var accountNames: [String] { Array(Set(gateway.requests.flatMap { $0.attempts.map(\.account) })).sorted() }

    private var rows: [RequestRecord] {
        gateway.requests.filter { record in
            let statusOK = switch filter {
            case .all: true
            case .failed: record.failed
            case .failover: record.isFailover
            }
            let clientOK = clientFilter.isEmpty || record.client == clientFilter
            let accountOK = accountFilter.isEmpty || record.attempts.contains { $0.account == accountFilter }
            return statusOK && clientOK && accountOK
        }
    }

    /// 当前展示详情的请求：未点选时默认选中第一条发生转移的记录
    private var selected: RequestRecord? {
        if let id = selection, let record = gateway.requests.first(where: { $0.id == id }) {
            return record
        }
        return rows.first(where: { $0.isFailover }) ?? rows.first
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if gateway.requests.isEmpty {
                emptyState
            } else {
                statBar
                filterBar
                table
                detail
            }
        }
    }

    // MARK: 空态

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "arrow.left.arrow.right.circle")
                .font(.system(size: 30))
                .foregroundColor(.secondary)
            Text(gateway.isListening ? "还没有请求" : "网关未开启")
                .font(.headline)
            Text(gateway.isListening
                 ? "工具通过网关发出的请求会记录在这里，包括每次尝试的账户、耗时与 token 用量。"
                 : "在「网关」页开启后，按「接入」页的配置把工具指向这里。")
                .font(.caption)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: 今日概览

    private var statBar: some View {
        let today = gateway.today
        let cacheHit = today.inputTokens > 0 ? Int(Double(today.cachedTokens) / Double(today.inputTokens) * 100) : 0
        return Card(padding: 14) {
            HStack(alignment: .center, spacing: 0) {
                StatItem(label: "今日请求", value: "\(today.requests)")
                statSeparator
                StatItem(label: "成功率", value: String(format: "%.1f%%", today.successRate))
                statSeparator
                StatItem(label: "转移", value: "\(today.failovers) 次")
                statSeparator
                StatItem(label: "中位首字", value: today.medianTTFT.map { elapsedText($0) } ?? "—")
                statSeparator
                StatItem(label: "输入 / 输出 tokens", value: "\(formatCompact(Double(today.inputTokens))) / \(formatCompact(Double(today.outputTokens)))")
                    .help("今日输入 \(today.inputTokens.formatted()) tokens，其中缓存命中 \(cacheHit)%；输出 \(today.outputTokens.formatted()) tokens")
            }
        }
    }

    private var statSeparator: some View {
        Rectangle()
            .fill(Color.secondary.opacity(0.15))
            .frame(width: 1, height: 28)
            .padding(.horizontal, 14)
    }

    // MARK: 筛选

    private var filterBar: some View {
        HStack(spacing: 12) {
            Picker("", selection: $filter) {
                ForEach(Filter.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()

            Picker("", selection: $clientFilter) {
                Text("全部客户端").tag("")
                ForEach(clients, id: \.self) { Text($0).tag($0) }
            }
            .labelsHidden()
            .frame(width: 132)

            Picker("", selection: $accountFilter) {
                Text("全部账户").tag("")
                ForEach(accountNames, id: \.self) { Text($0).tag($0) }
            }
            .labelsHidden()
            .frame(width: 124)

            Spacer()

            Button("清空") { gateway.clearRequests() }
                .buttonStyle(.borderless)
                .foregroundColor(.secondary)
                .help("只清除这里的列表，今日用量统计不受影响")
        }
    }

    // MARK: 表格

    /// 表格卡片撑满列表区的剩余高度，行少时下方留白，不留一条灰底的空档
    private var table: some View {
        GeometryReader { proxy in
            ScrollView {
                Card(padding: 0) {
                    VStack(alignment: .leading, spacing: 0) {
                        header
                        Divider()
                        ForEach(Array(rows.enumerated()), id: \.element.id) { index, record in
                            row(record)
                            if index < rows.count - 1 {
                                Divider()
                            }
                        }
                        if rows.isEmpty {
                            Text("没有符合条件的请求")
                                .font(.system(size: 13))
                                .foregroundColor(.secondary)
                                .padding(.vertical, 20)
                                .frame(maxWidth: .infinity)
                        }
                    }
                    .frame(minHeight: proxy.size.height, alignment: .top)
                }
            }
        }
        .frame(minHeight: 150, maxHeight: .infinity)
    }

    private var header: some View {
        HStack(spacing: 0) {
            Text("时间").frame(width: colTime, alignment: .leading)
            Text("客户端").frame(width: colClient, alignment: .leading)
            Text("模型").frame(maxWidth: .infinity, alignment: .leading)
            Text("账户").frame(width: colAccount, alignment: .leading)
            Text("状态").frame(width: colStatus, alignment: .leading)
            Text("耗时").frame(width: colElapsed, alignment: .trailing)
            Text("入 / 出").frame(width: colTokens, alignment: .trailing)
        }
        .font(.system(size: 11, weight: .medium))
        .foregroundColor(.secondary)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func row(_ record: RequestRecord) -> some View {
        let isSelected = record.id == selected?.id
        return HStack(spacing: 0) {
            Text(Self.timeFormatter.string(from: record.time))
                .font(.system(size: 12, design: .monospaced))
                .foregroundColor(.secondary)
                .frame(width: colTime, alignment: .leading)
            Text(record.client)
                .font(.system(size: 13))
                .lineLimit(1)
                .frame(width: colClient, alignment: .leading)
            HStack(spacing: 5) {
                if record.kind == .image {
                    Image(systemName: "photo")
                        .font(.system(size: 10))
                        .foregroundColor(.purple)
                        .help("生图请求")
                }
                Text(record.model.isEmpty ? "—" : record.model)
                    .font(.system(size: 12, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .padding(.trailing, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            Text(record.finalAccount)
                .font(.system(size: 13))
                .lineLimit(1)
                .frame(width: colAccount, alignment: .leading)
            HStack(spacing: 4) {
                if record.isFailover {
                    Image(systemName: "arrow.uturn.right.circle.fill")
                        .font(.system(size: 11))
                        .foregroundColor(.orange)
                        .help("已转移到其他账户")
                }
                if record.cancelled {
                    StatusPill(text: "取消", color: .secondary)
                } else if let status = record.status {
                    StatusPill(text: "\(status)", color: status >= 400 ? .red : .green)
                } else {
                    StatusPill(text: "失败", color: .red)
                }
            }
            .frame(width: colStatus, alignment: .leading)
            Text(elapsedText(record.totalMs))
                .font(.system(size: 12, design: .monospaced))
                .foregroundColor(.secondary)
                .frame(width: colElapsed, alignment: .trailing)
            Text(tokensText(record))
                .font(.system(size: 12, design: .monospaced))
                .foregroundColor(.secondary)
                .frame(width: colTokens, alignment: .trailing)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(isSelected ? Color.accentColor.opacity(0.10) : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture { selection = record.id }
    }

    // MARK: 详情

    @ViewBuilder
    private var detail: some View {
        if let record = selected {
            Card {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 10) {
                        Text("\(Self.timeFormatter.string(from: record.time)) · \(record.client)")
                            .font(.system(size: 14, weight: .semibold))
                        Text(record.model.isEmpty ? "—" : record.model)
                            .font(.system(size: 13, design: .monospaced))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                        if record.cancelled {
                            Tag("已取消", .secondary)
                        } else {
                            Tag(record.failed ? "失败" : "成功", record.failed ? .red : .green)
                        }
                        if record.isFailover {
                            Tag("已转移", .orange)
                        }
                        if record.kind == .image {
                            Tag("生图", .purple)
                            if let provider = record.provider {
                                Tag(provider.displayName, .secondary)
                            }
                        } else {
                            Tag(record.stream ? "流式" : "非流式", .secondary)
                        }
                        Spacer()
                        if let ttft = record.ttftMs {
                            metric("首字", elapsedText(ttft))
                        }
                        metric("总耗时", elapsedText(record.totalMs))
                    }
                    Divider()
                    HStack(alignment: .top, spacing: 24) {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(record.attempts) { attempt in
                                AttemptRow(attempt: attempt)
                            }
                        }
                        Spacer(minLength: 0)
                        if let usage = record.usage {
                            VStack(alignment: .trailing, spacing: 3) {
                                Text("tokens").font(.system(size: 11)).foregroundColor(.secondary)
                                Text("输入 \(usage.input.formatted())").font(.system(size: 12, design: .monospaced))
                                Text("缓存 \(usage.cached.formatted())").font(.system(size: 12, design: .monospaced)).foregroundColor(.secondary)
                                Text("输出 \(usage.output.formatted())").font(.system(size: 12, design: .monospaced))
                            }
                        }
                    }
                    if let error = record.error {
                        Text(error)
                            .font(.system(size: 12))
                            .foregroundColor(record.failed ? .red : .secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    private func metric(_ label: String, _ value: String) -> some View {
        VStack(alignment: .trailing, spacing: 1) {
            Text(verbatim: value)
                .font(.system(size: 13, weight: .semibold, design: .monospaced))
                .monospacedDigit()
            Text(label).font(.system(size: 11)).foregroundColor(.secondary)
        }
    }

    private func tokensText(_ record: RequestRecord) -> String {
        guard let usage = record.usage else { return "—" }
        return "\(formatCompact(Double(usage.input))) / \(formatCompact(Double(usage.output)))"
    }
}

/// 状态码小胶囊
struct StatusPill: View {
    let text: String
    let color: Color

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold, design: .monospaced))
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Capsule().fill(color.opacity(0.13)))
            .foregroundColor(color)
            .lineLimit(1)
    }
}

struct AttemptRow: View {
    let attempt: RequestAttempt

    private var failed: Bool { (attempt.status ?? 500) >= 400 }

    var body: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(failed ? Color.red : Color.green)
                .frame(width: 7, height: 7)
            Text(attempt.account)
                .font(.system(size: 13))
                .frame(width: 64, alignment: .leading)
            if let status = attempt.status {
                StatusPill(text: "\(status)", color: status >= 400 ? .red : .green)
            } else {
                StatusPill(text: "连接失败", color: .red)
            }
            Text(elapsedText(attempt.elapsedMs))
                .font(.system(size: 12, design: .monospaced))
                .foregroundColor(.secondary)
                .frame(width: 50, alignment: .leading)
            if let note = attempt.note {
                Text(note).font(.system(size: 12)).foregroundColor(.secondary).lineLimit(1)
            }
        }
    }
}
