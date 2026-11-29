import Foundation
import ServiceManagement

/// 直接运行应用可执行文件时支持的运维命令：做完一件事就退出，不建菜单栏项、不启动网关。
///
///   CodingBalance --issue-client-key "Claude Code"   新建一把客户端 Key，把明文打印到标准输出
///   CodingBalance --register-login-item               把本应用注册为登录时启动
///
/// 用应用自己的可执行文件来做这两件事，钥匙串条目的归属才是应用本身；
/// 从外部（比如 `security` 命令）写入的条目，应用读取时会被系统要求用户授权。
enum HeadlessCommand: Equatable {
    case issueClientKey(name: String)
    case registerLoginItem

    static func parse(_ arguments: [String]) -> HeadlessCommand? {
        var rest = Array(arguments.dropFirst())
        while let argument = rest.first {
            rest.removeFirst()
            switch argument {
            case "--issue-client-key":
                var name = rest.first ?? ""
                if !rest.isEmpty { rest.removeFirst() }
                name = name.trimmingCharacters(in: .whitespaces)
                return .issueClientKey(name: name.isEmpty ? "命令行创建" : name)
            case "--register-login-item":
                return .registerLoginItem
            default:
                continue
            }
        }
        return nil
    }

    static func describe(_ status: SMAppService.Status) -> String {
        switch status {
        case .enabled: return "已启用"
        case .notRegistered: return "未启用"
        case .requiresApproval: return "等待用户在「系统设置 → 通用 → 登录项」里批准"
        case .notFound: return "未找到"
        @unknown default: return "未知状态"
        }
    }
}
