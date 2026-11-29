import SwiftUI

// MARK: - 「网关」页：服务、调度、故障转移

struct GatewaySettingsPane: View {
    @EnvironmentObject var gateway: GatewayStore

    /// 绑定到设置的某个字段，写入时持久化
    private func setting<T>(_ keyPath: WritableKeyPath<GatewaySettings, T>) -> Binding<T> {
        Binding(get: { gateway.settings[keyPath: keyPath] }, set: { value in gateway.update { $0[keyPath: keyPath] = value } })
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                serviceCard
                routingCard
                failoverCard
                securityFootnote
            }
        }
    }

    // MARK: 服务

    private var statusSummary: String {
        guard gateway.settings.enabled else { return "已关闭" }
        guard gateway.isListening else { return "启动中…" }
        return "运行中 · 今日 \(gateway.today.requests) 次请求"
    }

    private var statusColor: Color {
        guard gateway.settings.enabled else { return .secondary.opacity(0.35) }
        return gateway.isListening ? .green : .orange
    }

    private var serviceCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Circle().fill(statusColor).frame(width: 9, height: 9)
                    Text("本地网关").font(.system(size: 15, weight: .semibold))
                    Text(statusSummary).font(.system(size: 12)).foregroundColor(.secondary)
                    Spacer()
                    // 总开关有启停副作用，不能只改设置
                    Toggle("", isOn: Binding(
                        get: { gateway.settings.enabled },
                        set: { gateway.setEnabled($0) }
                    ))
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .help("开启后，本机工具把 API 地址指向这里")
                }
                Divider()
                Text("接入地址").font(.system(size: 12)).foregroundColor(.secondary)
                HStack(spacing: 8) {
                    Text(verbatim: "http://127.0.0.1:")
                        .font(.system(size: 15, design: .monospaced))
                    TextField("端口", value: setting(\.port), format: .number.grouping(.never))
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 14, design: .monospaced))
                        .frame(width: 72)
                        .help("端口被占用时会自动改用下一个可用端口")
                    Button {
                        copyToPasteboard(gateway.baseURL)
                    } label: {
                        Label("复制", systemImage: "doc.on.doc")
                    }
                    .controlSize(.small)
                }
                if let message = gateway.statusMessage {
                    Caption(message, color: .orange, size: 12)
                }
                Caption("只监听本机，局域网访问不到。端口被占用时会自动换下一个。", size: 12)
            }
        }
    }

    // MARK: 调度

    private var routingCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                CardHeader("调度")
                SettingRow("策略", caption: RoutingStrategy.caption(for: gateway.settings.strategy)) {
                    Picker("", selection: setting(\.strategy)) {
                        ForEach(RoutingStrategy.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 190)
                }
                Divider()
                SettingRow("会话粘性", caption: "同一段对话固定走同一个账户，避免来回切换让提示词缓存失效。") {
                    Toggle("", isOn: setting(\.sessionAffinity))
                        .toggleStyle(.switch)
                        .labelsHidden()
                }
            }
        }
    }

    // MARK: 故障转移

    private var failoverCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 6) {
                CardHeader("故障转移")
                SettingRow("自动转移", caption: "账户出错时换下一个账户重试，只在响应开始返回前进行。") {
                    Toggle("", isOn: setting(\.autoFallback))
                        .toggleStyle(.switch)
                        .labelsHidden()
                }
                Divider()
                stepperRow("限流（429）退避上限", "\(gateway.settings.backoffCapMinutes) 分钟",
                           setting(\.backoffCapMinutes), in: 1...60,
                           help: "连续限流时冷却时间逐次加倍，最长不超过该值；若 5 小时额度已用尽，则冷却到窗口重置。")
                stepperRow("凭据错误（401 / 403）冷却", "\(gateway.settings.credentialCooldownMinutes) 分钟",
                           setting(\.credentialCooldownMinutes), in: 5...1440,
                           help: "Key 无效或受限时先让这个账户停下来，期间请求走别的账户。")
                stepperRow("临时错误（5xx / 网络中断）冷却", "\(gateway.settings.transientCooldownSeconds) 秒",
                           setting(\.transientCooldownSeconds), in: 5...300,
                           help: "上游故障或连不上时的冷却时间。")
            }
        }
    }

    /// 步进器行：说明放在悬停提示里，不在页面上占行
    private func stepperRow(_ title: String, _ value: String, _ binding: Binding<Int>,
                            in range: ClosedRange<Int>, help: String) -> some View {
        HStack(spacing: 8) {
            Text(title).font(.system(size: 14))
            Spacer()
            Text(verbatim: value)
                .font(.system(size: 13, design: .monospaced))
                .foregroundColor(.secondary)
                .frame(width: 76, alignment: .trailing)
            Stepper("", value: binding, in: range).labelsHidden()
        }
        .frame(minHeight: 28)
        .help(help)
    }

    /// 安全相关都是固定行为，一行带过
    private var securityFootnote: some View {
        HStack(spacing: 8) {
            Image(systemName: "lock.shield").foregroundColor(.secondary)
            Text("仅监听本机 · 客户端 Key 必填 · 拒绝网页请求 · 凭据存钥匙串")
                .font(.system(size: 12))
                .foregroundColor(.secondary)
        }
        .padding(.horizontal, 4)
        .help("网关只绑定 127.0.0.1；请求必须带有效的客户端 Key；带 Origin 的请求和 Host 不是回环地址的请求都会被拒绝；上游凭据与客户端 Key 都存在钥匙串，日志不记录密钥与对话内容。")
    }
}
