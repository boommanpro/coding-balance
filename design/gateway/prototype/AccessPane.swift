import SwiftUI

// MARK: - 「接入」页：接入地址、客户端 Key、工具配置

struct AccessPane: View {
    @EnvironmentObject var gateway: GatewayStore
    @State private var tool = 0
    @State private var selectedKey: UUID?

    private let tools = ["Claude Code", "Codex CLI", "OpenAI SDK", "cURL"]

    init() {
        _selectedKey = State(initialValue: DesignMocks.clientKeys.first?.id)
    }

    /// 片段里使用的那把 Key（掩码展示；复制时换成真实值）
    private var activeKey: ClientKey? {
        gateway.clientKeys.first { $0.id == selectedKey } ?? gateway.clientKeys.first
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            GroupBox {
                VStack(alignment: .leading, spacing: 10) {
                    endpointRow(title: "Anthropic 协议",
                                detail: "Claude Code 等 Anthropic 兼容工具",
                                url: gateway.baseURL)
                    Divider()
                    endpointRow(title: "OpenAI 协议",
                                detail: "Codex、OpenAI SDK 等 OpenAI 兼容工具",
                                url: gateway.baseURL + "/v1")
                    Text("工具只需填入地址和一把客户端 Key；真实上游密钥不会出现在任何工具的配置里。")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } label: {
                Label("接入地址", systemImage: "link")
            }

            GroupBox {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("\(gateway.clientKeys.count) 把 Key")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Spacer()
                        Button {} label: { Label("新建 Key", systemImage: "plus") }
                            .controlSize(.small)
                    }
                    ForEach(Array(gateway.clientKeys.enumerated()), id: \.element.id) { index, key in
                        ClientKeyRow(key: key)
                        if index < gateway.clientKeys.count - 1 {
                            Divider()
                        }
                    }
                    Text("每个工具单独一把 Key，泄露时可单独停用；Key 保存在钥匙串，可随时再次复制。")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } label: {
                Label("客户端 Key", systemImage: "key")
            }

            GroupBox {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 10) {
                        Text("工具")
                        Picker("", selection: $tool) {
                            ForEach(Array(tools.indices), id: \.self) { Text(tools[$0]).tag($0) }
                        }
                        .labelsHidden()
                        .frame(width: 150)
                        Spacer()
                        Text("客户端 Key")
                        Picker("", selection: $selectedKey) {
                            ForEach(gateway.clientKeys.filter(\.enabled)) { Text($0.name).tag(Optional($0.id)) }
                        }
                        .labelsHidden()
                        .frame(width: 160)
                        Button {} label: { Label("复制", systemImage: "doc.on.doc") }
                            .controlSize(.small)
                    }
                    Text("复制时会自动填入所选客户端 Key。")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    snippet
                }
            } label: {
                Label("工具配置", systemImage: "terminal")
            }
        }
    }

    private func endpointRow(title: String, detail: String, url: String) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(detail)
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
            Spacer()
            Text(url)
                .mono()
                .foregroundColor(.secondary)
            IconButton(systemImage: "doc.on.doc", help: "复制\(title)地址")
        }
    }

    // MARK: 配置片段

    private var snippetLines: [String] {
        let token = activeKey?.masked ?? "cbk-••••"
        switch tool {
        case 1:
            return [
                "# ~/.codex/config.toml",
                "[model_providers.coding-balance]",
                "name = \"Coding Balance\"",
                "base_url = \"\(gateway.baseURL)/v1\"",
                "env_key = \"CB_GATEWAY_KEY\"",
                "wire_api = \"chat\"",
            ]
        case 2:
            return [
                "from openai import OpenAI",
                "client = OpenAI(",
                "    base_url=\"\(gateway.baseURL)/v1\",",
                "    api_key=\"\(token)\",",
                ")",
            ]
        case 3:
            return [
                "curl \(gateway.baseURL)/v1/chat/completions \\",
                "  -H \"Authorization: Bearer \(token)\" \\",
                "  -H \"Content-Type: application/json\" \\",
                "  -d '{\"model\":\"kimi-k2.6\",",
                "      \"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}'",
            ]
        default:
            return [
                "# ~/.zshrc",
                "export ANTHROPIC_BASE_URL=\"\(gateway.baseURL)\"",
                "export ANTHROPIC_AUTH_TOKEN=\"\(token)\"",
                "export ANTHROPIC_MODEL=\"kimi-k2.6\"",
            ]
        }
    }

    private var snippet: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(snippetLines.enumerated()), id: \.offset) { _, line in
                Text(line)
                    .mono(.callout)
                    .lineLimit(1)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .textBackgroundColor)))
    }
}

struct ClientKeyRow: View {
    let key: ClientKey

    private static let timeFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm"
        return fmt
    }()

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "key.fill")
                .foregroundColor(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(key.name)
                    .font(.body.weight(.medium))
                Text(key.masked)
                    .mono(.caption)
                    .foregroundColor(.secondary)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                Text("今日 \(key.todayRequests) 次")
                    .font(.caption)
                Text(key.lastUsed.map { "最近 \(Self.timeFormatter.string(from: $0))" } ?? "未使用")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
            SwitchPill(on: key.enabled, small: true, disabled: !key.enabled)
            IconButton(systemImage: "doc.on.doc", help: "复制 Key")
            IconButton(systemImage: "trash", help: "删除", tint: .red)
        }
        .opacity(key.enabled ? 1 : 0.55)
    }
}
