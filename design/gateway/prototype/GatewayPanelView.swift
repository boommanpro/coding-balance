import SwiftUI

// MARK: - 弹窗「网关」页：运行状态、调度策略、账户池

struct GatewayPanelView: View {
    @EnvironmentObject var appState: AppState
    @EnvironmentObject var gateway: GatewayStore

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            statusCard
            strategyRow
            poolHeader
            poolCard
        }
    }

    // MARK: 状态卡

    private var statusCard: some View {
        Card(padding: 12) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Circle()
                        .fill(gateway.enabled ? Color.green : Color.secondary.opacity(0.35))
                        .frame(width: 8, height: 8)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(gateway.enabled ? "网关运行中" : "网关已关闭")
                            .font(.headline)
                        Text(verbatim: gateway.baseURL)
                            .mono(.caption)
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    SwitchPill(on: gateway.enabled, small: true)
                        .help("开启后，本机工具把 API 地址指向这里即可")
                }
                Text(gateway.enabled
                     ? "今日 \(gateway.today.requests) 次 · 成功率 \(gateway.today.successRateText) · 转移 \(gateway.today.failovers) 次"
                     : "开启后，工具只需填入这个地址和一把客户端 Key，真实密钥不会离开本应用。")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: 调度策略

    private var strategyRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("调度策略")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Spacer()
                Picker("", selection: $gateway.strategy) {
                    ForEach(RoutingStrategy.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 170)
            }
            Text(strategyCaption)
                .font(.caption2)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var strategyCaption: String {
        switch gateway.strategy {
        case .priority:
            return "按「账户」页顺序使用，前一个用尽或出错才轮到下一个。"
        case .quota:
            return "新会话分给剩余额度最多的账户；同一会话始终走同一账户。"
        }
    }

    // MARK: 账户池

    private var poolHeader: some View {
        HStack(spacing: 10) {
            SectionLabel(title: "账户池", detail: poolSummary)
            Button {} label: { Label("请求日志", systemImage: "list.bullet.rectangle") }
                .buttonStyle(.link)
                .font(.caption)
            Button {} label: { Label("接入配置", systemImage: "link") }
                .buttonStyle(.link)
                .font(.caption)
            Button {} label: { Label("网关设置", systemImage: "gearshape") }
                .buttonStyle(.link)
                .font(.caption)
        }
    }

    private var poolSummary: String? {
        let count = gateway.runtime.values.filter { $0.status.inPool }.count
        return count > 0 ? "\(count) 个账户参与调度" : nil
    }

    /// 所有供应商的账户池行（按供应商分组，组内即调度优先级）
    private var entries: [PoolEntry] {
        ProviderKind.allCases.flatMap {
            PoolBuilder.entries(for: $0, in: appState, gateway: gateway)
        }
    }

    private var poolCard: some View {
        Card(padding: 10) {
            VStack(alignment: .leading, spacing: 0) {
                let rows = entries
                ForEach(Array(rows.enumerated()), id: \.element.id) { index, entry in
                    PoolRowView(entry: entry,
                                metric: metricText(appState.balances[entry.id]),
                                showsPriority: gateway.strategy == .priority)
                    if index < rows.count - 1 {
                        Divider().padding(.vertical, 4)
                    }
                }
            }
        }
    }

    private func metricText(_ snapshot: BalanceSnapshot?) -> (value: String, caption: String)? {
        guard let snapshot else { return nil }
        if let five = snapshot.fiveHour {
            return ("\(Int(five.remainingPercent.rounded()))%", "5h 剩余")
        }
        if snapshot.plan == .credit, let primary = snapshot.primaryCredit, let summary = snapshot.creditSummary {
            return (summary, primary.label.hasPrefix("附赠") ? "附赠额度" : "余额")
        }
        return nil
    }
}

// MARK: - 账户池行

/// 账户池里的一行（弹窗与「账户」页共用）
struct PoolEntry: Identifiable {
    let account: Account
    let status: PoolStatus
    /// 池内顺序；不参与调度为 nil
    let priority: Int?
    var id: UUID { account.id }
}

@MainActor
enum PoolBuilder {
    /// 某供应商下的账户池行，按「账户」页的顺序（即调度优先级）
    static func entries(for kind: ProviderKind, in appState: AppState, gateway: GatewayStore) -> [PoolEntry] {
        var order = 0
        return appState.enabledAccounts
            .filter { $0.provider == kind }
            .map { account in
                let status = gateway.runtime[account.id]?.status ?? .excluded(reason: "未参与调度")
                var priority: Int?
                if status.inPool {
                    order += 1
                    priority = order
                }
                return PoolEntry(account: account, status: status, priority: priority)
            }
    }
}

extension ProviderKind {
    /// 紧凑场合下的短名称（账户池行内的小标签）
    var shortName: String {
        switch self {
        case .ark: return "方舟"
        case .venice: return "Venice"
        }
    }
}

struct PoolRowView: View {
    let entry: PoolEntry
    let metric: (value: String, caption: String)?
    let showsPriority: Bool

    var body: some View {
        HStack(spacing: 10) {
            PriorityBadge(priority: entry.priority, status: entry.status, showsPriority: showsPriority)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(entry.account.shortLabel)
                        .font(.callout)
                    Tag(entry.account.provider.shortName, .secondary)
                }
                Text(entry.status.title)
                    .font(.caption2)
                    .foregroundColor(entry.status.tint)
                    .lineLimit(1)
            }
            Spacer()
            if let metric {
                VStack(alignment: .trailing, spacing: 2) {
                    Text(metric.value)
                        .font(.system(.callout, design: .rounded).weight(.semibold))
                        .monospacedDigit()
                    Text(metric.caption)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }
        }
        .frame(minHeight: 28)
        .opacity(entry.status.inPool ? 1 : 0.6)
    }
}

/// 池内标识：优先级策略显示顺序号，额度优先显示状态点；不参与调度显示横线
struct PriorityBadge: View {
    let priority: Int?
    let status: PoolStatus
    let showsPriority: Bool

    var body: some View {
        ZStack {
            Circle()
                .fill(background)
                .frame(width: 18, height: 18)
            if let priority, showsPriority {
                Text("\(priority)")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(.accentColor)
            } else if status.inPool {
                Circle()
                    .fill(dotColor)
                    .frame(width: 6, height: 6)
            } else {
                Image(systemName: "minus")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundColor(.secondary)
            }
        }
    }

    private var background: Color {
        (priority != nil && showsPriority) ? Color.accentColor.opacity(0.14) : Color.secondary.opacity(0.12)
    }

    private var dotColor: Color {
        switch status {
        case .serving: return .green
        case .ready: return .secondary.opacity(0.7)
        case .cooling: return .orange
        case .excluded: return .secondary.opacity(0.4)
        }
    }
}

extension PoolStatus {
    /// 状态文字颜色：调度中绿色、冷却橙色、其余灰色
    var tint: Color {
        switch self {
        case .serving: return .green
        case .ready: return .secondary
        case .cooling: return .orange
        case .excluded: return .secondary
        }
    }
}
