import Foundation
import Security

/// 凭据存储。正式环境用钥匙串（KeychainStore），测试用内存实现
protocol SecretStore: AnyObject {
    func read(account: UUID, field: Account.SecretField) -> String?
    /// 写入；value 为空时删除条目
    func write(_ value: String, account: UUID, field: Account.SecretField) throws
    func delete(account: UUID, field: Account.SecretField)
    func deleteAll(account: UUID)

    func readClientKey(id: UUID) -> String?
    func writeClientKey(_ value: String, id: UUID) throws
    func deleteClientKey(id: UUID)
}

/// 登录钥匙串里的通用密码条目。整个应用只用一个条目，账户凭据和客户端 Key 都在里面。
///
/// 条目按创建它的应用的代码签名授权：同一应用读写不弹框，其他程序（包括同用户下由 agent 调起的
/// `security` 命令）读取时系统会弹出授权框，这是「本机的 coding 工具读不到真实密钥」的依据。
///
/// 为什么合并成一个条目：应用是 ad-hoc 签名，每次重新构建后签名都会变，新版本第一次读取时
/// macOS 会要求授权。授权是按条目弹的，条目越少，重新构建之后要点的次数越少。
final class KeychainStore: SecretStore {
    private let service: String
    private let lock = NSLock()
    /// 钥匙串内容的内存副本，首次访问时读入
    private var cache: Blob?
    private var loaded = false
    /// 读取失败（例如用户拒绝了授权）。此时不允许写入，免得用不完整的内容覆盖钥匙串
    private var loadError: Error?

    private struct Blob: Codable {
        /// 账户 UUID → 字段名 → 值
        var accounts: [String: [String: String]] = [:]
        /// 客户端 Key UUID → 明文
        var clientKeys: [String: String] = [:]
    }

    init(service: String = "com.codingbalance.menu") {
        self.service = service
    }

    // MARK: 账户凭据

    func read(account: UUID, field: Account.SecretField) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return loadLocked().accounts[account.uuidString]?[field.rawValue]
    }

    func write(_ value: String, account: UUID, field: Account.SecretField) throws {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        try updateLocked { blob in
            var fields = blob.accounts[account.uuidString] ?? [:]
            fields[field.rawValue] = trimmed.isEmpty ? nil : trimmed
            blob.accounts[account.uuidString] = fields.isEmpty ? nil : fields
        }
    }

    func delete(account: UUID, field: Account.SecretField) {
        try? updateLocked { blob in
            var fields = blob.accounts[account.uuidString] ?? [:]
            fields[field.rawValue] = nil
            blob.accounts[account.uuidString] = fields.isEmpty ? nil : fields
        }
    }

    func deleteAll(account: UUID) {
        try? updateLocked { $0.accounts[account.uuidString] = nil }
    }

    // MARK: 客户端 Key

    func readClientKey(id: UUID) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return loadLocked().clientKeys[id.uuidString]
    }

    func writeClientKey(_ value: String, id: UUID) throws {
        try updateLocked { $0.clientKeys[id.uuidString] = value }
    }

    func deleteClientKey(id: UUID) {
        try? updateLocked { $0.clientKeys[id.uuidString] = nil }
    }

    /// 测试用：钥匙串里现存的客户端 Key 数量
    var clientKeyCountForTesting: Int {
        lock.lock()
        defer { lock.unlock() }
        return loadLocked().clientKeys.count
    }

    // MARK: 内部（调用方已持有 lock）

    /// 读入并缓存钥匙串内容。没有条目或读不出来都按空内容处理，读不出来时记下错误
    private func loadLocked() -> Blob {
        if loaded { return cache ?? Blob() }
        loaded = true
        var query = baseQuery()
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        switch status {
        case errSecSuccess:
            guard let data = item as? Data, let blob = try? JSONDecoder().decode(Blob.self, from: data) else {
                loadError = KeychainError(status: errSecDecode)
                return Blob()
            }
            cache = blob
            return blob
        case errSecItemNotFound:
            return Blob()
        default:
            loadError = KeychainError(status: status)
            return Blob()
        }
    }

    private func updateLocked(_ change: (inout Blob) -> Void) throws {
        if let loadError { throw loadError }
        var blob = loadLocked()
        change(&blob)
        let data = try JSONEncoder().encode(blob)
        let query = baseQuery()
        let attributes: [String: Any] = [kSecValueData as String: data]
        switch SecItemUpdate(query as CFDictionary, attributes as CFDictionary) {
        case errSecSuccess:
            break
        case errSecItemNotFound:
            var add = query
            attributes.forEach { add[$0.key] = $0.value }
            let status = SecItemAdd(add as CFDictionary, nil)
            guard status == errSecSuccess else { throw KeychainError(status: status) }
        case let status:
            throw KeychainError(status: status)
        }
        cache = blob
    }

    private func baseQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "secrets",
        ]
    }
}

struct KeychainError: LocalizedError {
    let status: OSStatus

    var errorDescription: String? {
        let reason = SecCopyErrorMessageString(status, nil) as String? ?? "未知错误"
        return "钥匙串操作失败（\(status)）：\(reason)"
    }
}

/// 内存实现：测试与预览使用，进程退出即丢失
final class InMemorySecretStore: SecretStore {
    private let lock = NSLock()
    private var values: [String: String] = [:]

    private static func key(_ account: UUID, _ field: Account.SecretField) -> String {
        "\(account.uuidString).\(field.rawValue)"
    }

    func read(account: UUID, field: Account.SecretField) -> String? {
        lock.lock(); defer { lock.unlock() }
        return values[Self.key(account, field)]
    }

    func write(_ value: String, account: UUID, field: Account.SecretField) throws {
        lock.lock(); defer { lock.unlock() }
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        values[Self.key(account, field)] = trimmed.isEmpty ? nil : trimmed
    }

    func delete(account: UUID, field: Account.SecretField) {
        lock.lock(); defer { lock.unlock() }
        values[Self.key(account, field)] = nil
    }

    func deleteAll(account: UUID) {
        for field in Account.SecretField.allCases {
            delete(account: account, field: field)
        }
    }

    func readClientKey(id: UUID) -> String? {
        lock.lock(); defer { lock.unlock() }
        return values["clientkey.\(id.uuidString)"]
    }

    func writeClientKey(_ value: String, id: UUID) throws {
        lock.lock(); defer { lock.unlock() }
        values["clientkey.\(id.uuidString)"] = value
    }

    func deleteClientKey(id: UUID) {
        lock.lock(); defer { lock.unlock() }
        values["clientkey.\(id.uuidString)"] = nil
    }
}
