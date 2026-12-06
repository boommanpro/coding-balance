import Foundation

/// 账户持久化。
///
/// 非敏感字段写入 Application Support/CodingBalance/accounts.json；
/// 凭据（方舟 AK/SK、推理 API Key、Venice API Key）只存钥匙串。
/// 旧版本把凭据明文放在同一文件里，首次加载时自动迁入钥匙串并重写文件。
final class AccountStore {
    static let shared = AccountStore()

    private let fileURL: URL
    private let secrets: SecretStore
    /// 最近一次有凭据没能存入钥匙串的说明；非 nil 时这些凭据仍以明文留在文件里，界面会提示
    private(set) var secretStorageError: String?
    /// 钥匙串首次读入的结果：nil 表示读到了内容。启动日志带出去，账户显示「未配置 Key」时能查到根因
    var keychainLoadStatus: String? {
        (secrets as? KeychainStore)?.loadStatusDescription
    }

    init(fileURL: URL? = nil, secrets: SecretStore = KeychainStore()) {
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            let dir = base.appendingPathComponent("CodingBalance", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            self.fileURL = dir.appendingPathComponent("accounts.json")
        }
        self.secrets = secrets
    }

    func load() -> [Account] {
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        guard var accounts = try? JSONDecoder().decode([Account].self, from: data) else { return [] }

        var hadPlaintext = false
        for index in accounts.indices {
            let id = accounts[index].id
            for field in Account.SecretField.allCases {
                let fromFile = field.value(of: accounts[index]) ?? ""
                if fromFile.isEmpty {
                    field.set(secrets.read(account: id, field: field), on: &accounts[index])
                } else {
                    // 旧版本的明文凭据：写进钥匙串，随后重写文件
                    hadPlaintext = true
                    try? secrets.write(fromFile, account: id, field: field)
                }
            }
        }
        if hadPlaintext {
            // 以钥匙串里的结果为准：写不进去的账户保留文件里的值，交给 save 的明文回退
            for index in accounts.indices {
                for field in Account.SecretField.allCases {
                    if let stored = secrets.read(account: accounts[index].id, field: field) {
                        field.set(stored, on: &accounts[index])
                    }
                }
            }
            save(accounts)
        }
        return accounts
    }

    func save(_ accounts: [Account]) {
        secretStorageError = nil
        // 钥匙串写不进去的账户：凭据退回明文写文件（不能丢），其余账户的文件里仍然没有凭据
        var plaintextIDs = Set<UUID>()
        var failures: [String] = []
        for account in accounts {
            do {
                for field in Account.SecretField.allCases {
                    try secrets.write(field.value(of: account) ?? "", account: account.id, field: field)
                }
            } catch {
                plaintextIDs.insert(account.id)
                failures.append("\(account.shortLabel)：\((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)")
            }
        }
        if !failures.isEmpty {
            secretStorageError = "凭据未能存入钥匙串，以下账户仍以明文保存：\n" + failures.joined(separator: "\n")
        }

        guard var data = try? JSONEncoder().encode(accounts) else { return }
        if !plaintextIDs.isEmpty,
           let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            let byID = Dictionary(accounts.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let enriched = array.map { item -> [String: Any] in
                guard let raw = item["id"] as? String, let id = UUID(uuidString: raw),
                      let account = byID[id], plaintextIDs.contains(id) else { return item }
                var item = item
                for field in Account.SecretField.allCases {
                    if let value = field.value(of: account), !value.isEmpty {
                        item[field.rawValue] = value
                    }
                }
                return item
            }
            data = (try? JSONSerialization.data(withJSONObject: enriched)) ?? data
        }
        try? data.write(to: fileURL, options: .atomic)
    }

    /// 删除账户时一并清掉它在钥匙串里的凭据
    func deleteSecrets(for accountID: UUID) {
        secrets.deleteAll(account: accountID)
    }
}
