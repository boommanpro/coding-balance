import SwiftUI

// MARK: - 「接入」页：接入地址、客户端 Key、工具配置

struct AccessPane: View {
    @EnvironmentObject var gateway: GatewayStore
    @State private var tool: GatewaySnippetTool
    @State private var selectedKeyID: UUID?
    @State private var showNewKey = false
    /// 刚复制的是哪一项，用来短暂显示「已复制」
    @State private var copied: String?

    /// 默认展示对话工具的配置；可以指定成生图相关的片段
    init(initialTool: GatewaySnippetTool = .claudeCode) {
        _tool = State(initialValue: initialTool)
    }

    /// 片段可以用的 Key。工作台专用 Key 只能用于生图接口，对话工具的片段里不列它
    private var enabledKeys: [ClientKey] {
        gateway.clientKeys.filter { $0.enabled && (tool.isImage || $0.scope == .full) }
    }

    /// 片段里使用的那把 Key：优先用户选的，否则第一把可用的
    private var selectedKey: ClientKey? {
        enabledKeys.first { $0.id == selectedKeyID } ?? enabledKeys.first
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                addressCard
                keysCard
                snippetCard
            }
        }
        .sheet(isPresented: $showNewKey) {
            NewClientKeySheet()
        }
    }

    // MARK: 接入地址

    private var addressCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 14) {
                CardHeader("接入地址") {
                    if !gateway.isListening {
                        Tag("网关未开启", .orange)
                    }
                }
                addressRow(title: "Anthropic 协议", tools: "Claude Code 等", url: gateway.baseURL, id: "anthropic")
                Divider()
                addressRow(title: "OpenAI 协议", tools: "Codex、OpenAI SDK 等", url: gateway.openAIBaseURL, id: "openai")
            }
        }
    }

    private func addressRow(title: String, tools: String, url: String, id: String) -> some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 14, weight: .medium))
                Text(tools).font(.system(size: 12)).foregroundColor(.secondary)
            }
            Spacer()
            Text(verbatim: url)
                .font(.system(size: 14, design: .monospaced))
            Button {
                copy(url, id: id)
            } label: {
                Label(copied == id ? "已复制" : "复制", systemImage: "doc.on.doc")
            }
            .controlSize(.small)
        }
        .padding(.vertical, 2)
    }

    // MARK: 客户端 Key

    private var keysCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 0) {
                CardHeader("客户端 Key") {
                    Button {
                        showNewKey = true
                    } label: {
                        Label("新建", systemImage: "plus")
                    }
                    .controlSize(.small)
                }
                .padding(.bottom, 4)

                if gateway.clientKeys.isEmpty {
                    Caption("还没有 Key。新建一把，填进要接入的工具里。", size: 12)
                        .padding(.vertical, 12)
                }
                ForEach(Array(gateway.clientKeys.enumerated()), id: \.element.id) { index, key in
                    ClientKeyRow(key: key)
                    if index < gateway.clientKeys.count - 1 {
                        Divider()
                    }
                }

                if let error = gateway.keyStorageError {
                    Caption(error, color: .red, size: 12).padding(.top, 8)
                } else {
                    Caption("每个工具单独一把，泄露时单独停用。Key 存在钥匙串，随时可以再复制。带「工作台」标记的是网页工作台自动使用的专用 Key，只能用于生图接口。",
                            size: 12)
                        .padding(.top, 10)
                }
            }
        }
    }

    // MARK: 工具配置

    private var snippetLines: [String] {
        let baseURL = tool.isImage ? gateway.baseURL : tool.usesAnthropicBase ? gateway.baseURL : gateway.openAIBaseURL
        let maskedToken = selectedKey.map { ClientKeyMask.mask(gateway.clientKeyValue($0.id)) } ?? "cbk_••••••••"
        return GatewaySnippets.lines(for: tool, baseURL: baseURL, token: maskedToken)
    }

    private var snippetCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 14) {
                CardHeader("工具配置") {
                    if tool == .webStudio {
                        Button("打开工作台") { openWorkbench() }
                            .controlSize(.small)
                            .disabled(!gateway.isListening)
                            .help("在浏览器里打开生图工作台")
                    }
                    Button {
                        copySnippet()
                    } label: {
                        Label(copied == "snippet" ? "已复制" : "复制配置", systemImage: "doc.on.doc")
                    }
                    .controlSize(.small)
                    .disabled(selectedKey == nil)
                }
                Picker("", selection: $tool) {
                    ForEach(GatewaySnippetTool.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                // 工作台打开即用，片段里不涉及 Key，不用选
                if enabledKeys.count > 1, tool != .webStudio {
                    // 选择项用非可选值：选中的 Key 被停用或删除后回落到第一把可用的
                    HStack(spacing: 10) {
                        Text("客户端 Key").font(.system(size: 14))
                        Spacer()
                        Picker("", selection: Binding(
                            get: { selectedKey?.id ?? UUID() },
                            set: { selectedKeyID = $0 }
                        )) {
                            ForEach(enabledKeys) { Text($0.name).tag($0.id) }
                        }
                        .labelsHidden()
                        .frame(width: 180)
                    }
                }
                if enabledKeys.isEmpty {
                    Caption("先新建一把客户端 Key。", size: 12)
                } else {
                    CodeBlock(lines: snippetLines)
                }
            }
        }
    }

    // MARK: 复制

    private func copy(_ text: String, id: String) {
        copyToPasteboard(text)
        copied = id
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [id] in
            if copied == id { copied = nil }
        }
    }

    /// 在默认浏览器里打开网关托管的生图工作台
    private func openWorkbench() {
        guard gateway.isListening, let url = URL(string: gateway.baseURL + "/") else { return }
        NSWorkspace.shared.open(url)
    }

    private func copySnippet() {
        guard let key = selectedKey, let token = gateway.clientKeyValue(key.id) else { return }
        let baseURL = tool.isImage ? gateway.baseURL : tool.usesAnthropicBase ? gateway.baseURL : gateway.openAIBaseURL
        copy(GatewaySnippets.snippet(for: tool, baseURL: baseURL, token: token), id: "snippet")
    }
}

// MARK: - 客户端 Key 行

struct ClientKeyRow: View {
    @EnvironmentObject var gateway: GatewayStore
    let key: ClientKey
    @State private var copied = false

    private var usage: String {
        var parts = ["今日 \(gateway.requestsToday(for: key.id)) 次"]
        if let last = key.lastUsedAt {
            parts.append("最近 \(shortTime(last))")
        } else {
            parts.append("未使用")
        }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: "key.fill")
                .foregroundColor(.secondary)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(key.name).font(.system(size: 14, weight: .medium))
                    if key.scope == .workbench {
                        Tag("工作台", .purple)
                            .help("网页工作台自动使用的专用 Key，只能用于生图与工作台接口")
                    }
                }
                Text(verbatim: ClientKeyMask.mask(gateway.clientKeyValue(key.id)))
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundColor(.secondary)
            }
            Spacer()
            Text(verbatim: usage)
                .font(.system(size: 12))
                .foregroundColor(.secondary)
                .monospacedDigit()
            Toggle("", isOn: Binding(
                get: { key.enabled },
                set: { gateway.setClientKeyEnabled(key.id, $0) }
            ))
            .toggleStyle(.switch)
            .labelsHidden()
            .help("停用后，使用这把 Key 的工具会收到 401")
            IconButton(systemImage: copied ? "checkmark" : "doc.on.doc", help: copied ? "已复制" : "复制 Key") {
                if let token = gateway.clientKeyValue(key.id) {
                    copyToPasteboard(token)
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                }
            }
            IconButton(systemImage: "trash", help: "删除这把 Key", tint: .red) {
                gateway.deleteClientKey(key)
            }
        }
        .padding(.vertical, 11)
        .opacity(key.enabled ? 1 : 0.5)
    }
}

/// 界面里只显示 Key 的头尾
enum ClientKeyMask {
    static func mask(_ token: String?) -> String {
        guard let token, token.count > 12 else { return "cbk_••••••••" }
        return "cbk_" + String(repeating: "•", count: 8) + token.suffix(4)
    }
}

// MARK: - 新建客户端 Key

struct NewClientKeySheet: View {
    @EnvironmentObject var gateway: GatewayStore
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var generated: String?
    @State private var copied = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("新建客户端 Key")
                .font(.title3.weight(.semibold))

            if let token = generated {
                VStack(alignment: .leading, spacing: 8) {
                    Label("已生成", systemImage: "checkmark.circle.fill")
                        .font(.callout)
                        .foregroundColor(.green)
                    HStack(spacing: 8) {
                        Text(verbatim: token)
                            .mono()
                            .textSelection(.enabled)
                        Button {
                            copyToPasteboard(token)
                            copied = true
                        } label: {
                            Label(copied ? "已复制" : "复制", systemImage: "doc.on.doc")
                        }
                        .controlSize(.small)
                    }
                    Caption("Key 保存在钥匙串，之后可在「接入」页再次复制。", size: 12)
                }
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    TextField("名称，例如 Claude Code", text: $name)
                        .textFieldStyle(.roundedBorder)
                    Caption("每个工具单独一把 Key，泄露时可单独停用。", size: 12)
                }
            }

            if let error {
                Label(error, systemImage: "xmark.circle.fill")
                    .font(.system(size: 12))
                    .foregroundColor(.red)
            }

            HStack {
                Spacer()
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                if generated != nil {
                    Button("完成") { dismiss() }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                } else {
                    Button("生成") { generate() }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(20)
        .frame(width: 460)
    }

    private func generate() {
        do {
            generated = try gateway.createClientKey(named: name)
            error = nil
        } catch {
            self.error = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }
}
