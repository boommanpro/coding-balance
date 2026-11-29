import Foundation

/// 「接入」页提供配置片段的工具
enum GatewaySnippetTool: String, CaseIterable, Identifiable {
    case claudeCode = "Claude Code"
    case codex = "Codex CLI"
    case openAISDK = "OpenAI SDK"
    case curl = "cURL"
    case imageMCP = "生图 MCP"
    case webStudio = "Web 工作台"

    var id: String { rawValue }

    /// 片段用的是哪种协议的地址
    var usesAnthropicBase: Bool { self == .claudeCode }
    /// 生图的入口都在网关根地址下，不带 /v1
    var isImage: Bool { self == .imageMCP || self == .webStudio }
}

enum GatewaySnippets {
    /// 给工具用的接入片段。Anthropic 协议的地址不带 /v1（客户端自己补），OpenAI 协议的地址带 /v1
    static func snippet(for tool: GatewaySnippetTool, baseURL: String, token: String) -> String {
        lines(for: tool, baseURL: baseURL, token: token).joined(separator: "\n")
    }

    static func lines(for tool: GatewaySnippetTool, baseURL: String, token: String) -> [String] {
        switch tool {
        case .claudeCode:
            return [
                "# ~/.zshrc",
                "export ANTHROPIC_BASE_URL=\"\(baseURL)\"",
                "export ANTHROPIC_AUTH_TOKEN=\"\(token)\"",
                "export ANTHROPIC_MODEL=\"<模型名>\"",
            ]
        case .codex:
            return [
                "# ~/.codex/config.toml",
                "[model_providers.coding-balance]",
                "name = \"Coding Balance\"",
                "base_url = \"\(baseURL)/v1\"",
                "env_key = \"CB_GATEWAY_KEY\"",
                "wire_api = \"chat\"",
                "",
                "# 并导出环境变量：export CB_GATEWAY_KEY=\"\(token)\"",
            ]
        case .openAISDK:
            return [
                "from openai import OpenAI",
                "",
                "client = OpenAI(",
                "    base_url=\"\(baseURL)/v1\",",
                "    api_key=\"\(token)\",",
                ")",
            ]
        case .curl:
            return [
                "curl \(baseURL)/v1/chat/completions \\",
                "  -H \"Authorization: Bearer \(token)\" \\",
                "  -H \"Content-Type: application/json\" \\",
                "  -d '{\"model\":\"<模型名>\",",
                "      \"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}'",
            ]
        case .imageMCP:
            return [
                "# ~/.zcode/cli/config.json → mcp.servers（合并进现有对象，不要整个覆盖）",
                "\"coding-balance\": {",
                "  \"type\": \"http\",",
                "  \"url\": \"\(baseURL)/mcp\",",
                "  \"headers\": { \"Authorization\": \"Bearer \(token)\" }",
                "}",
            ]
        case .webStudio:
            return [
                "# 打开即用：页面自动使用「本地工作台」这把专用 Key，不需要填写",
                "工作台地址  \(baseURL)/",
            ]
        }
    }
}
