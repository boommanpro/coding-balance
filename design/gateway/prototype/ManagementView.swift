import SwiftUI

// MARK: - 管理窗口：账户 / 网关 / 接入 / 请求

struct ManagementView: View {
    @State private var tab: Tab

    enum Tab: String, CaseIterable, Identifiable {
        case accounts = "账户"
        case gateway = "网关"
        case access = "接入"
        case requests = "请求"
        var id: String { rawValue }
    }

    init(tab: Tab = .accounts) {
        _tab = State(initialValue: tab)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Coding Balance")
                .font(.title2.weight(.semibold))
            Picker("", selection: $tab) {
                ForEach(Tab.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 320)
            Divider()
            switch tab {
            case .accounts: AccountsPane()
            case .gateway: GatewaySettingsPane()
            case .access: AccessPane()
            case .requests: RequestsPane()
            }
        }
        .padding(20)
        .frame(width: 680)
        .frame(maxHeight: .infinity, alignment: .top)
    }
}

// MARK: - 「账户」页：原账户列表 + 网关调度状态

struct AccountsPane: View {
    @EnvironmentObject var appState: AppState
    @EnvironmentObject var gateway: GatewayStore
    @State private var proxyURL = ""

    /// 各账户对应的池内信息（已禁用的账户不在池内）
    private var entries: [UUID: PoolEntry] {
        var map: [UUID: PoolEntry] = [:]
        for kind in ProviderKind.allCases {
            for entry in PoolBuilder.entries(for: kind, in: appState, gateway: gateway) {
                map[entry.id] = entry
            }
        }
        return map
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(spacing: 0) {
                ForEach(appState.accounts) { account in
                    AccountRowView(account: account, entry: entries[account.id])
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                    if account.id != appState.accounts.last?.id {
                        Divider()
                    }
                }
            }
            .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .controlBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.black.opacity(0.08), lineWidth: 1))

            Text("拖动排序即网关调度优先级；关闭「调度」后该账户只监控额度、不转发请求。")
                .font(.caption)
                .foregroundColor(.secondary)

            HStack {
                Button {} label: { Label("添加账户", systemImage: "plus") }
                    .buttonStyle(.borderedProminent)
                Button("刷新全部") {}
                    .disabled(appState.enabledAccounts.isEmpty)
                Spacer()
                Button("退出登录全部") {}
                    .disabled(appState.accounts.isEmpty)
                    .foregroundColor(.secondary)
            }

            Divider()

            GroupBox {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("开机自启动")
                        Spacer()
                        SwitchPill(on: true)
                    }
                    Text("登录 macOS 后自动在菜单栏启动本应用。")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    Divider().padding(.vertical, 2)

                    HStack {
                        TextField("网络代理（可选）", text: $proxyURL)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(.body, design: .monospaced))
                        Button("保存") {}
                            .disabled(proxyURL.isEmpty)
                    }
                    Text("仅 Venice 请求使用；留空时跟随系统代理。")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            } label: {
                Label("通用", systemImage: "gearshape.2")
            }
        }
    }
}

struct AccountRowView: View {
    @EnvironmentObject var appState: AppState
    let account: Account
    let entry: PoolEntry?

    /// 该账户是否已配置推理凭据（可参与调度）
    private var hasInferenceKey: Bool {
        switch account.provider {
        case .ark: return !(account.inferenceKey ?? "").isEmpty
        case .venice: return !(account.apiKey ?? "").isEmpty
        }
    }

    private var status: PoolStatus { entry?.status ?? .excluded(reason: "已禁用") }

    var body: some View {
        HStack(spacing: 10) {
            PriorityBadge(priority: entry?.priority, status: status, showsPriority: true)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(account.name.isEmpty ? account.provider.displayName : account.name)
                        .font(.body.weight(.medium))
                    if account.isDisabled {
                        Tag("已禁用", .secondary)
                    }
                    if case .cooling = status {
                        Tag("冷却中", .orange)
                    }
                    if !account.isDisabled, !hasInferenceKey {
                        Tag("仅监控", .secondary)
                    }
                }
                Text("\(account.provider.displayName) · \(account.credentialPreview) · \(credentialNote)")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer()

            if let error = appState.errors[account.id] {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundColor(.orange)
                    .help(error)
            } else if appState.balances[account.id] != nil {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundColor(.green)
            }

            if hasInferenceKey {
                HStack(spacing: 6) {
                    Text("调度")
                        .font(.callout)
                    SwitchPill(on: account.routingEnabled ?? true, small: true, disabled: account.isDisabled)
                }
                .help("参与网关调度：关闭后该账户只监控额度")
            }

            Button {} label: {
                Image(systemName: account.isDisabled ? "play.circle" : "pause.circle")
            }
            .buttonStyle(.borderless)
            .help(account.isDisabled ? "启用账户" : "禁用账户")
        }
        .opacity(account.isDisabled ? 0.55 : 1)
    }

    private var credentialNote: String {
        switch account.provider {
        case .ark:
            return hasInferenceKey ? "推理 Key 已配置" : "未配置推理 Key"
        case .venice:
            return "余额与转发共用 Key"
        }
    }
}
