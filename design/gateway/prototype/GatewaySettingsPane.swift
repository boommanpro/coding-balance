import SwiftUI

// MARK: - 「网关」设置页：服务、调度策略、故障转移、安全

struct GatewaySettingsPane: View {
    @EnvironmentObject var gateway: GatewayStore

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            GroupBox {
                VStack(alignment: .leading, spacing: 10) {
                    SettingRow("启用本地网关") {
                        SwitchPill(on: gateway.enabled)
                    }
                    SettingRow("监听地址") {
                        HStack(spacing: 8) {
                            Text(verbatim: "http://127.0.0.1:")
                                .mono()
                                .foregroundColor(.secondary)
                            TextField("端口", value: $gateway.port, format: .number.grouping(.never))
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 66)
                            IconButton(systemImage: "doc.on.doc", help: "复制地址")
                        }
                    }
                    Label(statusText, systemImage: gateway.enabled ? "checkmark.circle.fill" : "circle")
                        .font(.caption)
                        .foregroundColor(gateway.enabled ? .green : .secondary)
                    Text("仅监听本机回环地址，局域网无法访问。关闭后，所有指向该地址的工具会连接失败。")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } label: {
                Label("服务", systemImage: "network")
            }

            GroupBox {
                VStack(alignment: .leading, spacing: 10) {
                    SettingRow("调度策略", caption: strategyCaption) {
                        Picker("", selection: $gateway.strategy) {
                            ForEach(RoutingStrategy.allCases) { Text($0.rawValue).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 180)
                    }
                    Divider()
                    SettingRow("会话粘性", caption: "同一会话固定走同一账户，避免来回切换造成提示词缓存失效。") {
                        SwitchPill(on: gateway.sessionAffinity)
                    }
                }
            } label: {
                Label("调度策略", systemImage: "arrow.triangle.branch")
            }

            GroupBox {
                VStack(alignment: .leading, spacing: 10) {
                    SettingRow("自动转移", caption: "账户出错时换下一个账户重试，只在响应开始返回前进行；关闭后出错即原样返回。") {
                        SwitchPill(on: gateway.autoFallback)
                    }
                    Divider()
                    SettingRow("限流（429）退避上限", caption: "连续限流时冷却时间逐次加倍，最长不超过该值；若 5 小时额度已用尽，则冷却到窗口重置。") {
                        Stepper("\(gateway.backoffCapMinutes) 分钟", value: $gateway.backoffCapMinutes, in: 1...60)
                    }
                    SettingRow("凭据错误（401 / 403）冷却") {
                        Stepper("\(gateway.credentialCooldownMinutes) 分钟", value: $gateway.credentialCooldownMinutes, in: 5...1440)
                    }
                    SettingRow("临时错误（5xx / 网络中断）冷却") {
                        Stepper("\(gateway.transientCooldownSeconds) 秒", value: $gateway.transientCooldownSeconds, in: 5...300)
                    }
                }
            } label: {
                Label("故障转移", systemImage: "arrow.uturn.right")
            }

            GroupBox {
                VStack(alignment: .leading, spacing: 10) {
                    InfoRow(title: "仅监听 127.0.0.1", detail: "局域网内的其他设备无法连接。")
                    InfoRow(title: "客户端 Key 必填", detail: "每个工具一把，可单独停用与吊销。")
                    InfoRow(title: "拒绝来自浏览器的请求", detail: "防止网页盗刷额度与 DNS 重绑定。")
                    InfoRow(title: "上游凭据存于钥匙串", detail: "账户配置文件不再包含明文密钥，日志不记录密钥与对话内容。")
                    Divider()
                    SettingRow("登录后自动开启网关", caption: "配合「开机自启动」，重启后无需手动开启。") {
                        SwitchPill(on: gateway.launchGatewayAtLogin)
                    }
                }
            } label: {
                Label("安全与存储", systemImage: "lock.shield")
            }
        }
    }

    private var statusText: String {
        guard gateway.enabled else { return "已关闭" }
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm"
        return "运行中 · 启动于 \(fmt.string(from: gateway.startedAt)) · 今日 \(gateway.today.requests) 次请求"
    }

    private var strategyCaption: String {
        switch gateway.strategy {
        case .priority:
            return "按「账户」页的顺序使用，前一个用尽或出错才轮到下一个。"
        case .quota:
            return "新会话分给剩余额度最多的账户：方舟看 5 小时窗口，Venice 看可消费余额。"
        }
    }
}
