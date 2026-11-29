import SwiftUI

// MARK: - 管理窗口：账户 / 网关 / 接入 / 请求

struct ManagementView: View {
    @EnvironmentObject var appState: AppState

    enum Tab: String, CaseIterable, Identifiable {
        case accounts = "账户"
        case gateway = "网关"
        case access = "接入"
        case requests = "请求"
        var id: String { rawValue }
    }

    var body: some View {
        // 窗口标题栏已经有应用名，页内不再重复；页签左对齐到内容边缘
        VStack(alignment: .leading, spacing: 0) {
            Picker("", selection: $appState.managementTab) {
                ForEach(Tab.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .padding(.bottom, 20)
            switch appState.managementTab {
            case .accounts: AccountsPane()
            case .gateway: GatewaySettingsPane()
            case .access: AccessPane()
            case .requests: RequestsPane()
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

// MARK: - 「账户」页：账户列表（顺序即调度优先级）+ 网关调度开关 + 通用设置

struct AccountsPane: View {
    @EnvironmentObject var appState: AppState
    @EnvironmentObject var gateway: GatewayStore
    @State private var editor: AccountEditor?
    @State private var launchError: String?
    @State private var proxyURL = UserDefaults.standard.string(forKey: VeniceProvider.proxyDefaultsKey) ?? ""
    @State private var savedProxyURL = (UserDefaults.standard.string(forKey: VeniceProvider.proxyDefaultsKey) ?? "")
        .trimmingCharacters(in: .whitespaces)
    @State private var proxySaved = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if appState.accounts.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "person.2.slash")
                        .font(.system(size: 32))
                        .foregroundColor(.secondary)
                    Text("暂无账户").font(.headline)
                    Text("添加火山方舟或 Venice 账户后，可在菜单栏查看额度/余额，并可开启网关转发。")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 180)
            } else {
                List {
                    ForEach(appState.accounts) { account in
                        AccountRowView(account: account) { editor = AccountEditor(account: account) }
                    }
                    .onMove { offsets, destination in
                        appState.moveAccounts(from: offsets, to: destination)
                    }
                    .onDelete { offsets in
                        offsets.map { appState.accounts[$0] }.forEach { appState.deleteAccount($0) }
                    }
                }
                .listStyle(.inset)
                .scrollContentBackground(.hidden)
                .background(RoundedRectangle(cornerRadius: 14).fill(Color(nsColor: .controlBackgroundColor)))
                .frame(minHeight: 160)
                Caption("拖动排序即网关调度优先级；关闭「调度」后该账户只监控额度、不转发请求。", size: 12)
            }

            if let error = appState.secretStorageError {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.system(size: 12))
                    .foregroundColor(.orange)
            }

            HStack {
                Button {
                    editor = AccountEditor(account: nil)
                } label: {
                    Label("添加账户", systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
                Button("刷新全部") { appState.refreshAll() }
                    .disabled(appState.enabledAccounts.isEmpty)
                Spacer()
                Button("退出登录全部") { appState.logoutAll() }
                    .disabled(appState.accounts.isEmpty)
                    .foregroundColor(.secondary)
            }

            Card {
                VStack(alignment: .leading, spacing: 12) {
                    CardHeader("通用")
                    SettingRow("登录 macOS 后自动启动", caption: "需将应用放在「应用程序」文件夹后该功能才会生效。") {
                        Toggle("", isOn: Binding(
                            get: { appState.launchAtLoginEnabled },
                            set: { enabled in
                                if let error = appState.setLaunchAtLogin(enabled) {
                                    launchError = error
                                }
                            }
                        ))
                        .toggleStyle(.switch)
                        .labelsHidden()
                    }
                    Divider()
                    HStack(spacing: 10) {
                        TextField("网络代理（可选）", text: $proxyURL)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(.body, design: .monospaced))
                            .help("例如 http://127.0.0.1:7897；仅 Venice 请求使用，留空走系统代理")
                        Button(proxySaved ? "已保存" : "保存") { saveProxy() }
                            .disabled(proxyURL.trimmingCharacters(in: .whitespaces) == savedProxyURL)
                    }
                    Caption("仅 Venice 请求使用（api.venice.ai 需可直连或经代理访问）；留空时跟随系统代理。网关转发 Venice 请求时也用这个代理。", size: 12)
                }
            }
        }
        .alert("无法设置开机自启动", isPresented: Binding(
            get: { launchError != nil },
            set: { if !$0 { launchError = nil } }
        )) {
            Button("好", role: .cancel) {}
        } message: {
            Text(launchError ?? "")
        }
        .sheet(item: $editor) { editor in
            AccountEditorView(account: editor.account) { account, validated in
                Task {
                    try? await appState.upsertAccount(account, validateFirst: validated)
                }
                self.editor = nil
            }
        }
    }

    /// 保存代理配置；网关在运行时重建上游会话，让新代理立即生效
    private func saveProxy() {
        let trimmed = proxyURL.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty {
            UserDefaults.standard.removeObject(forKey: VeniceProvider.proxyDefaultsKey)
        } else {
            UserDefaults.standard.set(trimmed, forKey: VeniceProvider.proxyDefaultsKey)
        }
        savedProxyURL = trimmed
        proxySaved = true
        gateway.reloadNetwork()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { proxySaved = false }
    }
}

// MARK: - 账户行

struct AccountRowView: View {
    @EnvironmentObject var appState: AppState
    @EnvironmentObject var gateway: GatewayStore
    let account: Account
    var onEdit: () -> Void

    /// 是否配置了推理凭据（可参与调度）
    private var hasInferenceKey: Bool { account.inferenceSecret != nil }

    private var status: PoolStatus { gateway.poolStatus(for: account) }

    /// 同供应商里的池内序号
    private var priority: Int? {
        guard status.inPool else { return nil }
        return appState.enabledAccounts
            .filter { $0.provider == account.provider && gateway.poolStatus(for: $0).inPool }
            .firstIndex(where: { $0.id == account.id })
            .map { $0 + 1 }
    }

    var body: some View {
        HStack(spacing: 10) {
            PriorityBadge(priority: priority, status: status, showsPriority: true)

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
                Toggle("调度", isOn: Binding(
                    get: { account.routingEnabled ?? true },
                    set: { appState.setRouting($0, for: account) }
                ))
                .toggleStyle(.switch)
                .controlSize(.small)
                .disabled(account.isDisabled)
                .help("参与网关调度：关闭后该账户只监控额度")
            }

            Button {
                appState.setDisabled(!account.isDisabled, for: account)
            } label: {
                Image(systemName: account.isDisabled ? "play.circle" : "pause.circle")
            }
            .buttonStyle(.borderless)
            .help(account.isDisabled ? "启用账户" : "禁用账户：停止刷新并移出账户切换，保留配置")
        }
        .opacity(account.isDisabled ? 0.55 : 1)
        .contextMenu {
            Button("编辑") { onEdit() }
            Button(account.isDisabled ? "启用" : "禁用") {
                appState.setDisabled(!account.isDisabled, for: account)
            }
            Button("删除", role: .destructive) { appState.deleteAccount(account) }
        }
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
