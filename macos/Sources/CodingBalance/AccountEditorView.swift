import SwiftUI

/// 用于 sheet(item:) 的编辑态包装
struct AccountEditor: Identifiable {
    let id = UUID()
    var account: Account?
}

// MARK: - 账户编辑表单

/// 添加 / 编辑账户。方舟分「额度查询」（AK/SK）与「网关转发」（推理 API Key，可选）两组；
/// Venice 的 API Key 同时用于查询与转发
struct AccountEditorView: View {
    let account: Account?
    let onSave: (Account, Bool) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var provider: ProviderKind
    @State private var accessKey: String
    @State private var secretKey: String
    @State private var apiKey: String
    /// 方舟推理 API Key
    @State private var inferenceKey: String
    @State private var routingEnabled: Bool
    /// 账单日（每月几号刷新），0 = 未设置；仅 Venice 使用
    @State private var billingDay: Int
    @State private var isTesting = false
    @State private var testResult: String?
    @State private var testSuccess = false

    private static let dayFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.dateFormat = "MM-dd"
        fmt.timeZone = .current
        return fmt
    }()

    init(account: Account?, onSave: @escaping (Account, Bool) -> Void) {
        self.account = account
        self.onSave = onSave
        _name = State(initialValue: account?.name ?? "")
        _provider = State(initialValue: account?.provider ?? .ark)
        _accessKey = State(initialValue: account?.accessKey ?? "")
        _secretKey = State(initialValue: account?.secretKey ?? "")
        _apiKey = State(initialValue: account?.apiKey ?? "")
        _inferenceKey = State(initialValue: account?.inferenceKey ?? "")
        // 旧数据缺省为参与调度
        _routingEnabled = State(initialValue: account?.routingEnabled ?? true)
        let storedBillingDay = account?.billingDay ?? 0
        _billingDay = State(initialValue: (1...31).contains(storedBillingDay) ? storedBillingDay : 0)
    }

    private var isEditing: Bool { account != nil }

    private var trimmedInferenceKey: String { inferenceKey.trimmingCharacters(in: .whitespaces) }

    /// 该平台是否已有推理凭据（决定「参与网关调度」能否打开）
    private var hasInferenceKey: Bool {
        switch provider {
        case .ark: return !trimmedInferenceKey.isEmpty
        case .venice: return !apiKey.trimmingCharacters(in: .whitespaces).isEmpty
        }
    }

    private var canSave: Bool {
        switch provider {
        case .ark:
            return !accessKey.trimmingCharacters(in: .whitespaces).isEmpty &&
                !secretKey.trimmingCharacters(in: .whitespaces).isEmpty
        case .venice:
            return !apiKey.trimmingCharacters(in: .whitespaces).isEmpty
        }
    }

    /// 左列标签宽度；所有行的标签右对齐到同一列
    private static let labelWidth: CGFloat = 116

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(isEditing ? "编辑账户" : "添加账户")
                .font(.title3.weight(.semibold))

            Card {
                VStack(alignment: .leading, spacing: 14) {
                    formRow("账户名称") {
                        TextField("例如：我的 Pro 套餐", text: $name)
                            .textFieldStyle(.roundedBorder)
                    }
                    formRow("平台") {
                        Picker("", selection: $provider) {
                            ForEach(ProviderKind.allCases) { p in
                                Text(p.displayName).tag(p)
                            }
                        }
                        .labelsHidden()
                        .fixedSize()
                        .disabled(isEditing) // 暂不允许切换平台，后续扩展
                    }
                }
            }

            switch provider {
            case .ark:
                Card {
                    VStack(alignment: .leading, spacing: 14) {
                        CardHeader("额度查询")
                        formRow("Access Key ID") { keyField("Access Key ID", $accessKey) }
                        formRow("Secret Access Key") { keyField("Secret Access Key", $secretKey) }
                    }
                }
                Card {
                    VStack(alignment: .leading, spacing: 14) {
                        CardHeader("网关转发") { Tag("可选", .secondary) }
                        formRow("推理 API Key",
                                caption: "在方舟控制台「API Key 管理」创建，调用走 Coding Plan 额度；不填则该账户只监控额度、不参与调度。") {
                            keyField("推理 API Key", $inferenceKey)
                        }
                        Divider()
                        routingRow
                    }
                }
            case .venice:
                Card {
                    VStack(alignment: .leading, spacing: 14) {
                        CardHeader("额度查询")
                        formRow("API Key",
                                caption: "在 venice.ai/settings/api 生成；Inference / Admin 类型均可查询余额与限流。") {
                            keyField("API Key", $apiKey)
                        }
                        formRow("账单日", caption: billingCaption) {
                            Picker("", selection: $billingDay) {
                                Text("未设置").tag(0)
                                ForEach(1...31, id: \.self) { day in
                                    Text("每月 \(day) 日").tag(day)
                                }
                            }
                            .labelsHidden()
                            .fixedSize()
                            .help("附赠额度与账户订阅绑定、按月刷新，接口不返回该日期；按实际账单日填写后，余额卡显示本期周期与距刷新天数（当月天数不足时按月末计）")
                        }
                    }
                }
                Card {
                    VStack(alignment: .leading, spacing: 14) {
                        CardHeader("网关转发")
                        Caption("Venice 的 API Key 同时用于查询余额与转发请求，无需另外填写。", size: 12)
                            .padding(.leading, Self.labelWidth + 12)
                        Divider()
                        routingRow
                    }
                }
            }

            if let testResult = testResult {
                Label(testResult, systemImage: testSuccess ? "checkmark.circle.fill" : "xmark.circle.fill")
                    .font(.system(size: 13))
                    .foregroundColor(testSuccess ? .green : .red)
            }

            HStack {
                Button(isTesting ? "测试中…" : "测试连接") {
                    testConnection()
                }
                .disabled(isTesting || !canSave)
                .help("用额度查询凭据做一次查询，验证能否读取额度")

                Spacer()

                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)

                Button("保存") {
                    save()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!canSave)
            }
        }
        .padding(20)
        .frame(width: 520)
    }

    // MARK: - 表单行

    /// 表单行：左列是右对齐的标签，右侧控件占满；说明放在控件下方、与控件左对齐
    private func formRow<Control: View>(_ label: String, caption: String? = nil,
                                        controlAlignment: VerticalAlignment = .firstTextBaseline,
                                        @ViewBuilder control: () -> Control) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: controlAlignment, spacing: 12) {
                Text(label)
                    .font(.system(size: 13))
                    .foregroundColor(.secondary)
                    .frame(width: Self.labelWidth, alignment: .trailing)
                control()
            }
            if let caption {
                Caption(caption, size: 12)
                    .padding(.leading, Self.labelWidth + 12)
            }
        }
    }

    private func keyField(_ placeholder: String, _ text: Binding<String>) -> some View {
        SecureField(placeholder, text: text)
            .textFieldStyle(.roundedBorder)
            .font(.system(.body, design: .monospaced))
    }

    /// 「参与网关调度」开关：没有推理凭据时不可用
    private var routingRow: some View {
        formRow("参与网关调度",
                caption: hasInferenceKey
                    ? "关闭后该账户只监控额度，网关不把请求转给它。"
                    : "先填写推理凭据，才能参与网关调度。",
                controlAlignment: .center) {
            Toggle("", isOn: $routingEnabled)
                .toggleStyle(.switch)
                .labelsHidden()
                .disabled(!hasInferenceKey)
        }
    }

    /// 账单日下方的说明：已选择时预览本期周期，便于确认账单日填得对不对
    private var billingCaption: String {
        if let cycle = previewCycle {
            return "本期 \(Self.dayFormatter.string(from: cycle.start)) ~ \(Self.dayFormatter.string(from: cycle.lastDay)) · \(cycle.daysRemaining) 天后刷新"
        }
        return "附赠额度每月在此日刷新，与账户订阅绑定；不确定可留空。"
    }

    private func testConnection() {
        guard canSave else { return }
        isTesting = true
        testResult = nil
        let candidate = buildAccount()
        Task {
            do {
                try await makeProvider(candidate.provider).validate(account: candidate)
                await MainActor.run {
                    testResult = "连接成功，凭据有效"
                    testSuccess = true
                    isTesting = false
                }
            } catch {
                await MainActor.run {
                    testResult = (error as? ProviderError)?.errorDescription ?? error.localizedDescription
                    testSuccess = false
                    isTesting = false
                }
            }
        }
    }

    /// 表单中已选账单日对应的本期周期（未选择时为 nil）
    private var previewCycle: BillingCycle? {
        billingDay > 0 ? BillingCycle.current(day: billingDay) : nil
    }

    private func buildAccount() -> Account {
        let inference = provider == .ark ? trimmedInferenceKey : ""
        return Account(id: account?.id ?? UUID(),
                       name: name.trimmingCharacters(in: .whitespaces),
                       provider: provider,
                       accessKey: accessKey.trimmingCharacters(in: .whitespaces),
                       secretKey: secretKey.trimmingCharacters(in: .whitespaces),
                       apiKey: provider == .venice ? apiKey.trimmingCharacters(in: .whitespaces) : nil,
                       // 禁用状态不在表单里改，原样保留；账单日仅 Venice 账户使用
                       disabled: account?.disabled,
                       billingDay: provider == .venice && billingDay > 0 ? billingDay : nil,
                       inferenceKey: inference.isEmpty ? nil : inference,
                       // 没有推理凭据的账户谈不上是否参与调度，不保存这个值
                       routingEnabled: hasInferenceKey ? routingEnabled : nil)
    }

    private func save() {
        onSave(buildAccount(), false)
    }
}
