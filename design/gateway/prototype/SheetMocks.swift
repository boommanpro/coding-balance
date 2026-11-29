import SwiftUI

// MARK: - 表单设计稿

/// 账户编辑表单（方舟）：在原有 AK/SK 之外新增「推理 API Key」与「参与网关调度」
struct AccountEditorMockView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("添加账户")
                .font(.title3.weight(.semibold))

            Form {
                TextField("账户名称（可选）", text: .constant("主号"))
                    .textFieldStyle(.roundedBorder)
                Picker("平台", selection: .constant(ProviderKind.ark)) {
                    ForEach(ProviderKind.allCases) { Text($0.displayName).tag($0) }
                }

                Section("额度查询") {
                    SecureField("Access Key ID", text: .constant("AKLTNDg0ZjItNWU0Mi00ZDg0"))
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.body, design: .monospaced))
                    SecureField("Secret Access Key", text: .constant("••••••••••••"))
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.body, design: .monospaced))
                }

                Section("网关转发（可选）") {
                    SecureField("推理 API Key", text: .constant("••••••••••••"))
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.body, design: .monospaced))
                    Text("在方舟控制台「API Key 管理」创建，调用走 Coding Plan 额度；不填则该账户只监控额度、不参与调度。")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    HStack {
                        Text("参与网关调度")
                        Spacer()
                        SwitchPill(on: true, small: true)
                    }
                    Label("连接成功，凭据有效", systemImage: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundColor(.green)
                }
            }

            HStack {
                Button("测试连接") {}
                Spacer()
                Button("取消") {}
                Button("保存") {}
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 460)
    }
}

/// 新建客户端 Key（生成后的状态）
struct NewKeySheetMockView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("新建客户端 Key")
                .font(.title3.weight(.semibold))

            VStack(alignment: .leading, spacing: 6) {
                TextField("名称，例如 Claude Code", text: .constant("Cursor"))
                    .textFieldStyle(.roundedBorder)
                Text("每个工具单独一把 Key，泄露时可单独停用。")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                Label("已生成", systemImage: "checkmark.circle.fill")
                    .font(.callout)
                    .foregroundColor(.green)
                HStack(spacing: 8) {
                    Text(verbatim: "cbk_•••••••••••••••••••••••••")
                        .mono()
                        .textSelection(.enabled)
                    Button {} label: { Image(systemName: "doc.on.doc") }
                        .buttonStyle(.borderless)
                        .help("复制 Key")
                }
                Text("Key 保存在钥匙串，之后可在「接入」页再次复制。")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            HStack {
                Spacer()
                Button("完成") {}
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 460)
    }
}
