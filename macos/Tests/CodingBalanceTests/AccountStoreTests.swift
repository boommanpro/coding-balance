import XCTest
@testable import CodingBalance

final class AccountStoreTests: XCTestCase {
    private let id = UUID()
    private let veniceID = UUID()
    private var directory: URL!
    private var fileURL: URL!
    private var secrets: InMemorySecretStore!

    override func setUp() {
        super.setUp()
        directory = temporaryDirectory()
        fileURL = directory.appendingPathComponent("accounts.json")
        secrets = InMemorySecretStore()
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    /// 旧版本的 accounts.json：凭据明文
    private func writeLegacyFile() throws {
        let legacy = """
        [
          {"id":"\(id.uuidString)","name":"主号","provider":"ark","accessKey":"AK-legacy","secretKey":"SK-legacy","billingDay":null},
          {"id":"\(veniceID.uuidString)","name":"主账户","provider":"venice","accessKey":"","secretKey":"","apiKey":"venice-legacy","billingDay":1}
        ]
        """
        try Data(legacy.utf8).write(to: fileURL)
    }

    func testMigratesPlaintextSecretsToKeychainAndRewritesFile() throws {
        try writeLegacyFile()
        let accounts = AccountStore(fileURL: fileURL, secrets: secrets).load()

        XCTAssertEqual(accounts.count, 2)
        XCTAssertEqual(accounts[0].accessKey, "AK-legacy")
        XCTAssertEqual(accounts[0].secretKey, "SK-legacy")
        XCTAssertEqual(accounts[1].apiKey, "venice-legacy")
        XCTAssertEqual(accounts[1].billingDay, 1)
        XCTAssertEqual(secrets.read(account: id, field: .accessKey), "AK-legacy")
        XCTAssertEqual(secrets.read(account: id, field: .secretKey), "SK-legacy")
        XCTAssertEqual(secrets.read(account: veniceID, field: .apiKey), "venice-legacy")

        let rewritten = try String(contentsOf: fileURL, encoding: .utf8)
        XCTAssertFalse(rewritten.contains("AK-legacy"))
        XCTAssertFalse(rewritten.contains("SK-legacy"))
        XCTAssertFalse(rewritten.contains("venice-legacy"))
        XCTAssertTrue(rewritten.contains("\"billingDay\":1"))
    }

    func testReloadsFromKeychainWithoutPlaintext() throws {
        try writeLegacyFile()
        _ = AccountStore(fileURL: fileURL, secrets: secrets).load()

        // 第二次加载：文件里已经没有明文，凭据全部来自钥匙串
        let accounts = AccountStore(fileURL: fileURL, secrets: secrets).load()
        XCTAssertEqual(accounts[0].accessKey, "AK-legacy")
        XCTAssertEqual(accounts[1].apiKey, "venice-legacy")
    }

    func testMissingKeychainEntriesLeaveAccountsInPlaceWithEmptyCredentials() throws {
        try writeLegacyFile()
        _ = AccountStore(fileURL: fileURL, secrets: secrets).load()

        // 钥匙串条目没了（比如换了机器、或被清掉）：账户还在，凭据为空
        let accounts = AccountStore(fileURL: fileURL, secrets: InMemorySecretStore()).load()
        XCTAssertEqual(accounts.count, 2)
        XCTAssertEqual(accounts[0].accessKey, "")
        XCTAssertNil(accounts[1].apiKey)
    }

    func testSaveKeepsSecretsOutOfTheFile() throws {
        let store = AccountStore(fileURL: fileURL, secrets: secrets)
        var account = makeArkAccount("主号", inferenceKey: "inference-1", routing: false)
        account.accessKey = "AK"
        account.secretKey = "SK"
        store.save([account])

        let json = try String(contentsOf: fileURL, encoding: .utf8)
        XCTAssertFalse(json.contains("inference-1"))
        XCTAssertFalse(json.contains("\"AK\""))
        XCTAssertFalse(json.contains("\"SK\""))
        XCTAssertTrue(json.contains("\"routingEnabled\":false"))
        XCTAssertNil(store.secretStorageError)
        XCTAssertEqual(secrets.read(account: account.id, field: .accessKey), "AK")
        XCTAssertEqual(secrets.read(account: account.id, field: .inferenceKey), "inference-1")
    }

    func testKeepsPlaintextWhenKeychainWriteFails() throws {
        let store = AccountStore(fileURL: fileURL, secrets: FailingSecretStore())
        var account = makeArkAccount("主号", inferenceKey: "inference-1")
        account.accessKey = "AK"
        store.save([account])

        // 钥匙串写不进去时不能丢凭据：退回明文保存，并留下提示
        let json = try String(contentsOf: fileURL, encoding: .utf8)
        XCTAssertTrue(json.contains("\"AK\""))
        XCTAssertTrue(json.contains("inference-1"))
        XCTAssertNotNil(store.secretStorageError)
        // 重新加载：凭据从文件的明文里读回来，账户照常可用
        let reloaded = store.load()
        XCTAssertEqual(reloaded.first?.accessKey, "AK")
        XCTAssertEqual(reloaded.first?.inferenceKey, "inference-1")
        XCTAssertEqual(reloaded.first?.participatesInRouting, true)
    }

    func testDeleteSecrets() {
        let store = AccountStore(fileURL: fileURL, secrets: secrets)
        var account = makeArkAccount("主号", inferenceKey: "inference-1")
        account.accessKey = "AK"
        store.save([account])
        XCTAssertNotNil(secrets.read(account: account.id, field: .accessKey))

        store.deleteSecrets(for: account.id)
        XCTAssertNil(secrets.read(account: account.id, field: .accessKey))
        XCTAssertNil(secrets.read(account: account.id, field: .inferenceKey))
    }
}

/// 所有写入都失败的存储，用来测试钥匙串不可用时的回退
private final class FailingSecretStore: SecretStore {
    func read(account: UUID, field: Account.SecretField) -> String? { nil }
    func write(_ value: String, account: UUID, field: Account.SecretField) throws {
        throw KeychainError(status: errSecInteractionNotAllowed)
    }
    func delete(account: UUID, field: Account.SecretField) {}
    func deleteAll(account: UUID) {}
    func readClientKey(id: UUID) -> String? { nil }
    func writeClientKey(_ value: String, id: UUID) throws {
        throw KeychainError(status: errSecInteractionNotAllowed)
    }
    func deleteClientKey(id: UUID) {}
}
