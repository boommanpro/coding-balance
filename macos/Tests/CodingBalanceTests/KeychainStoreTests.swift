import Security
import XCTest
@testable import CodingBalance

/// 走真实的登录钥匙串验证 KeychainStore。用一次性的服务名，不碰应用的正式条目，结束后清掉
final class KeychainStoreTests: XCTestCase {
    private var service: String!
    private var store: KeychainStore!

    override func setUp() {
        super.setUp()
        service = "com.codingbalance.menu.tests.\(UUID().uuidString)"
        store = KeychainStore(service: service)
    }

    override func tearDown() {
        SecItemDelete([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
        ] as CFDictionary)
        super.tearDown()
    }

    func testRoundTripsThroughTheLoginKeychain() throws {
        let account = UUID()
        try store.write("AK", account: account, field: .accessKey)
        try store.write(" SK ", account: account, field: .secretKey)
        try store.writeClientKey("cbk_one", id: account)

        // 新实例不依赖内存缓存，读的就是钥匙串里的内容
        let fresh = KeychainStore(service: service)
        XCTAssertEqual(fresh.read(account: account, field: .accessKey), "AK")
        XCTAssertEqual(fresh.read(account: account, field: .secretKey), "SK", "写入时去掉首尾空白")
        XCTAssertNil(fresh.read(account: account, field: .apiKey))
        XCTAssertEqual(fresh.readClientKey(id: account), "cbk_one")
    }

    func testUpdatesAndDeletesSingleFields() throws {
        let account = UUID()
        let other = UUID()
        try store.write("AK", account: account, field: .accessKey)
        try store.write("SK", account: account, field: .secretKey)
        try store.write("other", account: other, field: .accessKey)
        try store.write("AK-2", account: account, field: .accessKey)

        let fresh = KeychainStore(service: service)
        XCTAssertEqual(fresh.read(account: account, field: .accessKey), "AK-2", "后写的覆盖先写的")
        XCTAssertEqual(fresh.read(account: account, field: .secretKey), "SK")

        // 空值等于删除该字段；删光后账户条目消失，别的账户不受影响
        try fresh.write("", account: account, field: .secretKey)
        try fresh.delete(account: account, field: .accessKey)
        let after = KeychainStore(service: service)
        XCTAssertNil(after.read(account: account, field: .secretKey))
        XCTAssertNil(after.read(account: account, field: .accessKey))
        XCTAssertEqual(after.read(account: other, field: .accessKey), "other")

        after.deleteAll(account: other)
        XCTAssertNil(KeychainStore(service: service).read(account: other, field: .accessKey))
    }

    func testClientKeysCanBeDeleted() throws {
        let key = UUID()
        try store.writeClientKey("cbk_one", id: key)
        try store.writeClientKey("cbk_two", id: UUID())
        let fresh = KeychainStore(service: service)
        fresh.deleteClientKey(id: key)
        XCTAssertNil(KeychainStore(service: service).readClientKey(id: key))
        XCTAssertEqual(KeychainStore(service: service).clientKeyCountForTesting, 1)
    }

    func testServiceWithoutItemsHasNoValues() {
        let empty = KeychainStore(service: "com.codingbalance.menu.tests.empty.\(UUID().uuidString)")
        XCTAssertNil(empty.read(account: UUID(), field: .apiKey))
        XCTAssertNil(empty.readClientKey(id: UUID()))
    }

    func testAccountStoreMigratesPlaintextIntoRealKeychain() throws {
        // 旧版的明文账户文件 → 迁入真实钥匙串 → 文件里不再有明文 → 另一个实例从钥匙串读回
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("accounts.json")
        let id = UUID()
        let legacy = #"[{"id":"\#(id.uuidString)","name":"主号","provider":"venice","accessKey":"","secretKey":"","apiKey":"venice-plain"}]"#
        try Data(legacy.utf8).write(to: fileURL)

        let accounts = AccountStore(fileURL: fileURL, secrets: store).load()
        XCTAssertEqual(accounts.first?.apiKey, "venice-plain")
        XCTAssertNil(AccountStore(fileURL: fileURL, secrets: store).secretStorageError)
        let json = try String(contentsOf: fileURL, encoding: .utf8)
        XCTAssertFalse(json.contains("venice-plain"))

        let anotherProcess = KeychainStore(service: service)
        XCTAssertEqual(AccountStore(fileURL: fileURL, secrets: anotherProcess).load().first?.apiKey, "venice-plain")
    }
}
