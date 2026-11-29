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

    private var enabled: Binding<Bool> {
        Binding(get: { gateway.settings.enabled }, set: { gateway.setEnabled($0) })
    }

    private var statusTitle: String {
        guard gateway.settings.enabled else { return "网关已关闭" }
        return gateway.isListening ? "网关运行中" : "网关启动中…"
    }

    private var statusColor: Color {
        guard gateway.settings.enabled else { return .secondary.opacity(0.35) }
        return gateway.isListening ? .green : .orange
    }

    /// 状态卡第二行：没开时说明怎么用；开了但没账户时提示去配置；正常时给今日概览
    private var statusDetail: (text: String, color: Color) {
        guard gateway.settings.enabled else {
            return ("开启后，工具只需填入这个地址和一把客户端 Key，真实密钥不会离开本应用。", .secondary)
        }
        if gateway.routableAccountCount == 0 {
            return ("没有可调度的账户：请为方舟账户填写推理 API Key，或在「账户」页打开「调度」。", .orange)
        }
        let today = gateway.today
        return ("今日 \(today.requests) 次 · 成功率 \(String(format: "%.1f%%", today.successRate)) · 转移 \(today.failovers) 次", .secondary)
    }

    private var statusCard: some View {
        Card(padding: 12) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 8, height: 8)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(statusTitle).font(.headline)
                        if gateway.settings.enabled {
                            Text(verbatim: gateway.baseURL)
                                .mono(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                    Spacer()
                    Toggle("", isOn: enabled)
                        .toggleStyle(.switch)
                        .labelsHidden()
                        .controlSize(.small)
                        .help("开启后，本机工具把 API 地址指向这里即可")
                }
                if let message = gateway.statusMessage {
                    Caption(message, color: .orange)
                }
                let detail = statusDetail
                Caption(detail.text, color: detail.color)
            }
        }
    }

    // MARK: 调度策略

    private var strategy: Binding<RoutingStrategy> {
        Binding(get: { gateway.settings.strategy }, set: { value in gateway.update { $0.strategy = value } })
    }

    private var strategyRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("调度策略")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Spacer()
                Picker("", selection: strategy) {
                    ForEach(RoutingStrategy.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 170)
            }
            Caption(RoutingStrategy.caption(for: gateway.settings.strategy))
                .font(.caption2)
        }
    }

    // MARK: 账户池

    private var poolHeader: some View {
        HStack(spacing: 10) {
            SectionLabel(title: "账户池", detail: poolSummary)
            Button {
                appState.openManagement(.requests)
            } label: {
                Label("请求日志", systemImage: "list.bullet.rectangle")
            }
            .buttonStyle(.link)
            .font(.caption)
            Button {
                appState.openManagement(.access)
            } label: {
                Label("接入配置", systemImage: "link")
            }
            .buttonStyle(.link)
            .font(.caption)
            Button {
                appState.openManagement(.gateway)
            } label: {
                Label("网关设置", systemImage: "gearshape")
            }
            .buttonStyle(.link)
            .font(.caption)
        }
    }

    private var poolSummary: String? {
        let count = gateway.routableAccountCount
        return count > 0 ? "\(count) 个账户参与调度" : nil
    }

    private var poolCard: some View {
        Card(padding: 10) {
            let accounts = appState.enabledAccounts
            if accounts.isEmpty {
                Text("暂无账户。在「账户」页添加后，这里显示各账户的调度状态。")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 10)
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(accounts.enumerated()), id: \.element.id) { index, account in
                        PoolRowView(account: account,
                                    status: gateway.poolStatus(for: account),
                                    priority: priority(of: account),
                                    metric: metric(for: account),
                                    showsPriority: gateway.settings.strategy == .priority)
                        if index < accounts.count - 1 {
                            Divider().padding(.vertical, 4)
                        }
                    }
                }
            }
        }
    }

    /// 池内序号：同供应商里按「账户」页顺序编号；不参与调度的为 nil
    private func priority(of account: Account) -> Int? {
        guard gateway.poolStatus(for: account).inPool else { return nil }
        return appState.enabledAccounts
            .filter { $0.provider == account.provider && gateway.poolStatus(for: $0).inPool }
            .firstIndex(where: { $0.id == account.id })
            .map { $0 + 1 }
    }

    private func metric(for account: Account) -> (value: String, caption: String)? {
        guard let snapshot = appState.balances[account.id] else { return nil }
        if let five = snapshot.fiveHour {
            return ("\(Int(five.remainingPercent.rounded()))%", "5h 剩余")
        }
        if snapshot.plan == .credit, let primary = snapshot.primaryCredit, let summary = snapshot.creditSummary {
            return (summary, primary.label.hasPrefix("附赠") ? "附赠额度" : "余额")
        }
        return nil
    }
}

// MARK: - 策略说明

extension RoutingStrategy {
    /// 一句话说明当前策略
    static func caption(for strategy: RoutingStrategy) -> String {
        switch strategy {
        case .priority:
            return "按「账户」页顺序使用，前一个用尽或出错才轮到下一个。"
        case .quota:
            return "新会话分给剩余额度最多的账户；同一会话始终走同一账户。"
        }
    }
}

// MARK: - 账户池行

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
    let account: Account
    let status: PoolStatus
    let priority: Int?
    let metric: (value: String, caption: String)?
    let showsPriority: Bool

    var body: some View {
        HStack(spacing: 10) {
            PriorityBadge(priority: priority, status: status, showsPriority: showsPriority)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(account.shortLabel).font(.callout)
                    Tag(account.provider.shortName, .secondary)
                }
                Text(status.title)
                    .font(.caption2)
                    .foregroundColor(status.tint)
                    .lineLimit(1)
            }
            Spacer()
            if let metric {
                VStack(alignment: .trailing, spacing: 2) {
                    Text(metric.value)
                        .font(.system(.callout, design: .rounded).weight(.semibold))
                        .monospacedDigit()
                    Text(metric.caption).font(.caption2).foregroundColor(.secondary)
                }
            }
        }
        .frame(minHeight: 28)
        .opacity(status.inPool ? 1 : 0.6)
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
                .fill((priority != nil && showsPriority) ? Color.accentColor.opacity(0.14) : Color.secondary.opacity(0.12))
                .frame(width: 18, height: 18)
            if let priority, showsPriority {
                Text("\(priority)")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(.accentColor)
            } else if status.inPool {
                Circle().fill(dotColor).frame(width: 6, height: 6)
            } else {
                Image(systemName: "minus")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundColor(.secondary)
            }
        }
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
    var title: String {
        switch self {
        case .serving(let sessions): return "调度中 · \(sessions) 个会话"
        case .ready: return "就绪"
        case .cooling(let until, let reason): return "冷却至 \(shortTime(until)) · \(reason)"
        case .excluded(let reason): return reason
        }
    }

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
