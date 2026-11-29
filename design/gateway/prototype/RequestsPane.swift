import SwiftUI

// MARK: - 「请求」页：今日概览、筛选、请求列表、选中请求的尝试轨迹

struct RequestsPane: View {
    @EnvironmentObject var gateway: GatewayStore
    @State private var filter: Filter = .all
    @State private var clientFilter = 0
    @State private var accountFilter = 0
    @State private var selection: UUID?

    enum Filter: String, CaseIterable, Identifiable {
        case all = "全部"
        case failed = "失败"
        case failover = "已转移"
        var id: String { rawValue }
    }

    private let clients = ["全部客户端", "Claude Code", "ZCode", "脚本"]
    private let accountNames = ["全部账户", "主号", "备用号", "小号", "主账户"]

    // 列宽（表头与行共用，保证对齐）
    private let colTime: CGFloat = 62
    private let colClient: CGFloat = 96
    private let colModel: CGFloat = 170
    private let colAccount: CGFloat = 64
    private let colStatus: CGFloat = 56
    private let colElapsed: CGFloat = 54
    private let colTokens: CGFloat = 98

    private static let timeFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm:ss"
        return fmt
    }()

    private var rows: [RequestRecord] {
        gateway.requests.filter { record in
            switch filter {
            case .all: return true
            case .failed: return record.failed
            case .failover: return record.isFailover
            }
        }
    }

    /// 当前展示详情的请求：未点选时默认选中第一条发生转移的记录
    private var selected: RequestRecord? {
        if let id = selection, let record = gateway.requests.first(where: { $0.id == id }) {
            return record
        }
        return gateway.requests.first(where: { $0.isFailover }) ?? gateway.requests.first
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            summary
            filterBar
            Card(padding: 10) {
                VStack(alignment: .leading, spacing: 0) {
                    header
                    Divider().padding(.vertical, 6)
                    ForEach(rows) { record in
                        row(record)
                    }
                }
            }
            detail
        }
    }

    // MARK: 概览

    private var summary: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                StatTile(title: "今日请求", value: "\(gateway.today.requests)")
                StatTile(title: "成功率", value: gateway.today.successRateText)
                StatTile(title: "转移", value: "\(gateway.today.failovers) 次")
                StatTile(title: "中位首字", value: "0.8 s")
            }
            Text("今日输入 1.24M tokens（缓存命中 72%）· 输出 210K")
                .font(.caption)
                .foregroundColor(.secondary)
        }
    }

    private var filterBar: some View {
        HStack(spacing: 10) {
            Picker("", selection: $filter) {
                ForEach(Filter.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 220)

            Picker("", selection: $clientFilter) {
                ForEach(Array(clients.indices), id: \.self) { Text(clients[$0]).tag($0) }
            }
            .labelsHidden()
            .frame(width: 140)

            Picker("", selection: $accountFilter) {
                ForEach(Array(accountNames.indices), id: \.self) { Text(accountNames[$0]).tag($0) }
            }
            .labelsHidden()
            .frame(width: 130)

            Spacer()

            Button("清空") {}
                .controlSize(.small)
        }
    }

    // MARK: 表格

    private var header: some View {
        HStack(spacing: 0) {
            Text("时间").font(.caption2).foregroundColor(.secondary).frame(width: colTime, alignment: .leading)
            Text("客户端").font(.caption2).foregroundColor(.secondary).frame(width: colClient, alignment: .leading)
            Text("模型").font(.caption2).foregroundColor(.secondary).frame(width: colModel, alignment: .leading)
            Text("账户").font(.caption2).foregroundColor(.secondary).frame(width: colAccount, alignment: .leading)
            Text("状态").font(.caption2).foregroundColor(.secondary).frame(width: colStatus, alignment: .leading)
            Text("耗时").font(.caption2).foregroundColor(.secondary).frame(width: colElapsed, alignment: .trailing)
            Text("入 / 出").font(.caption2).foregroundColor(.secondary).frame(width: colTokens, alignment: .trailing)
        }
        .padding(.horizontal, 10)
    }

    private func row(_ record: RequestRecord) -> some View {
        let isSelected = record.id == selected?.id
        return HStack(spacing: 0) {
            Text(Self.timeFormatter.string(from: record.time))
                .mono(.caption)
                .foregroundColor(.secondary)
                .frame(width: colTime, alignment: .leading)
            Text(record.client)
                .font(.callout)
                .lineLimit(1)
                .frame(width: colClient, alignment: .leading)
            Text(record.model)
                .mono(.caption)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(width: colModel, alignment: .leading)
            Text(record.finalAccount)
                .font(.callout)
                .lineLimit(1)
                .frame(width: colAccount, alignment: .leading)
            HStack(spacing: 3) {
                if record.isFailover {
                    Image(systemName: "arrow.uturn.right.circle.fill")
                        .font(.caption2)
                        .foregroundColor(.orange)
                        .help("已转移到其他账户")
                }
                Text("\(record.status)")
                    .mono(.caption)
                    .fontWeight(.semibold)
                    .foregroundColor(record.failed ? .red : .green)
            }
            .frame(width: colStatus, alignment: .leading)
            Text(Self.elapsed(record.totalMs))
                .mono(.caption)
                .foregroundColor(.secondary)
                .frame(width: colElapsed, alignment: .trailing)
            Text(tokensText(record))
                .mono(.caption)
                .foregroundColor(.secondary)
                .frame(width: colTokens, alignment: .trailing)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(isSelected ? AnyShapeStyle(Color.accentColor.opacity(0.12)) : AnyShapeStyle(Color.clear))
        .contentShape(Rectangle())
        .onTapGesture { selection = record.id }
    }

    // MARK: 详情

    @ViewBuilder
    private var detail: some View {
        if let record = selected {
            Card {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        Text("\(Self.timeFormatter.string(from: record.time)) · \(record.client)")
                            .font(.headline)
                        Text(record.model)
                            .mono(.callout)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                        Tag(record.failed ? "失败" : "成功", record.failed ? .red : .green)
                        if record.isFailover {
                            Tag("已转移", .orange)
                        }
                        Tag(record.stream ? "流式" : "非流式", .secondary)
                        Spacer()
                        if let ttft = record.ttftMs {
                            Text("首字 \(Self.elapsed(ttft))")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        Text("总耗时 \(Self.elapsed(record.totalMs))")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    Divider()
                    Text("尝试轨迹")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(record.attempts) { attempt in
                            AttemptRow(attempt: attempt)
                        }
                    }
                    if let prompt = record.promptTokens {
                        Divider()
                        Text("用量 · 输入 \(prompt.formatted())（缓存命中 \(record.cachedTokens?.formatted() ?? "0")）· 输出 \(record.completionTokens?.formatted() ?? "0") tokens")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
            }
        }
    }

    // MARK: 格式化

    static func elapsed(_ ms: Int) -> String {
        ms >= 1000 ? String(format: "%.1fs", Double(ms) / 1000) : "\(ms)ms"
    }

    private func tokensText(_ record: RequestRecord) -> String {
        guard let prompt = record.promptTokens, let completion = record.completionTokens else { return "—" }
        return "\(formatCompact(Double(prompt))) / \(formatCompact(Double(completion)))"
    }
}

struct AttemptRow: View {
    let attempt: RequestAttempt

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(attempt.status >= 400 ? Color.red : Color.green)
                .frame(width: 6, height: 6)
            Text(attempt.account)
                .font(.callout)
                .frame(width: 60, alignment: .leading)
            Text("\(attempt.status)")
                .mono(.caption)
                .fontWeight(.semibold)
                .foregroundColor(attempt.status >= 400 ? .red : .green)
                .frame(width: 34, alignment: .leading)
            Text(RequestsPane.elapsed(attempt.elapsedMs))
                .mono(.caption)
                .foregroundColor(.secondary)
                .frame(width: 50, alignment: .leading)
            if let note = attempt.note {
                Text(note)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
        }
    }
}
