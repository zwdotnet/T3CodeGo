import AgentAppCore
import Foundation
import Security
import XCTest

final class HostIsolationTests: XCTestCase {
    override func setUp() {
        super.setUp()
        HostIdentity.configure()
    }

    @MainActor
    func testHostNamespacesAndDynamicVersion() async {
        let host = AgentAppIdentity.current
        let previous = AgentAppIdentity.hermesGoDefault
        XCTAssertEqual(host, HostIdentity.identity)
        XCTAssertEqual(host.keychainService, "dev.t3codego.app")
        XCTAssertNotEqual(host.appName, previous.appName)
        XCTAssertNotEqual(host.storageDirectoryName, previous.storageDirectoryName)
        XCTAssertNotEqual(host.keychainService, previous.keychainService)
        XCTAssertNotEqual(host.keychainSecretPrefix, previous.keychainSecretPrefix)
        XCTAssertNotEqual(host.subsystemPrefix, previous.subsystemPrefix)
        XCTAssertNotEqual(host.logFileName, previous.logFileName)
        XCTAssertNotEqual(host.notificationPrefix, previous.notificationPrefix)
        XCTAssertEqual(AppLogger.shared.activeLogURL.lastPathComponent, host.logFileName)
        XCTAssertEqual(NotificationActionManager.makeApprovalIdentifier(
            serverId: "connection", sessionId: "thread", approvalId: "request"
        ), "t3codego-approval-connection-thread-request")
        XCTAssertEqual(AppVersion.fullDisplayString(from: [
            "CFBundleShortVersionString": "9.8.7", "CFBundleVersion": "654"
        ]), "v9.8.7 (654)")
    }

    func testUnregisteredBackendAndDefaultDownloadBuilder() {
        let registry = AgentBackendRegistry()
        registry.register(.custom, isDefault: true) {
            fatalError("未注册的类型不能调用默认构造器")
        }
        XCTAssertNil(registry.makeBackend(for: .openAICompatible))
        XCTAssertNil(LinkResolver.fileDownloadURLBuilder("/local/file", .empty))
    }

    func testOriginIncludesSchemeHostAndEffectivePort() {
        let origin = URL(string: "https://desktop.example/base/")
        XCTAssertTrue(LinkResolver.isSameOrigin(URL(string: "https://DESKTOP.example:443/health"), as: origin))
        XCTAssertFalse(LinkResolver.isSameOrigin(URL(string: "http://desktop.example/health"), as: origin))
        XCTAssertFalse(LinkResolver.isSameOrigin(URL(string: "https://desktop.example:8443/health"), as: origin))
        XCTAssertFalse(LinkResolver.isSameOrigin(URL(string: "https://other.example/health"), as: origin))
    }

    func testReopenAndRemoveOnlyTheTestScope() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let path = directory.appendingPathComponent("cache.sqlite3")
        let suite = "dev.t3codego.tests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let driver = TestKeychain()
        KeychainStore.setTestingDriver(driver.driver)
        defer {
            KeychainStore.setTestingDriver(nil)
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }

        do {
            let database = LocalCacheDatabase(databaseURL: path)
            database.upsertSession(id: "thread", sortTimestamp: 0, value: "other",
                                   serverId: "another-connection", archived: false)
            let check = StorageCheck(database: database, defaults: defaults)
            let before = await check.inspect()
            XCTAssertEqual(before, .empty)
            let created = await check.create()
            XCTAssertEqual(created, .verified)
            XCTAssertEqual(driver.service, HostIdentity.identity.keychainService)
            XCTAssertEqual(driver.account, HostIdentity.identity.keychainSecretPrefix + ".storage-check")
        }

        let reopened = LocalCacheDatabase(databaseURL: path)
        let check = StorageCheck(database: reopened, defaults: defaults)
        let loaded = await check.inspect()
        XCTAssertEqual(loaded, .verified)
        let original = driver.data
        driver.data = Data(UUID().uuidString.utf8)
        let mismatched = await check.create()
        XCTAssertEqual(mismatched, .incomplete)
        driver.data = original
        driver.failDeletion = true
        let failedRemoval = await check.remove()
        XCTAssertEqual(failedRemoval, .incomplete)
        let retained = await check.inspect()
        XCTAssertEqual(retained, .verified)
        driver.failDeletion = false
        let removed = await check.remove()
        XCTAssertEqual(removed, .empty)
        XCTAssertNil(driver.data)
        XCTAssertEqual(reopened.loadSessionsSync(String.self, serverId: "another-connection", archived: false), ["other"])

        driver.failAddition = true
        let failedAdd = await check.create()
        XCTAssertEqual(failedAdd, .incomplete)
        let afterFailedAdd = await check.inspect()
        XCTAssertEqual(afterFailedAdd, .empty)
        driver.failAddition = false

        reopened.simulateInsertFailureAtRowIndex = 0
        let interrupted = await check.create()
        XCTAssertEqual(interrupted, .incomplete)
        XCTAssertNil(driver.data)
        let afterRollback = await check.inspect()
        XCTAssertEqual(afterRollback, .empty)
        reopened.simulateInsertFailureAtRowIndex = nil
        let retried = await check.create()
        XCTAssertEqual(retried, .verified)
        let cleaned = await check.remove()
        XCTAssertEqual(cleaned, .empty)
        XCTAssertEqual(reopened.loadSessionsSync(String.self, serverId: "another-connection", archived: false), ["other"])
    }
}

/// 无宿主的单测进程通过底座预留接口记录 service 和 account；设备自检使用系统驱动。
private final class TestKeychain {
    var data: Data?
    var service: String?
    var account: String?
    var failAddition = false
    var failDeletion = false

    private func matches(_ query: [String: Any]) -> Bool {
        service == query[kSecAttrService as String] as? String &&
            account == query[kSecAttrAccount as String] as? String
    }

    var driver: KeychainDriver {
        KeychainDriver(
            update: { query, attrs in
                guard self.matches(query), self.data != nil else { return errSecItemNotFound }
                self.data = attrs[kSecValueData as String] as? Data
                return errSecSuccess
            },
            add: { attrs in
                if self.failAddition { return errSecIO }
                self.account = attrs[kSecAttrAccount as String] as? String
                self.service = attrs[kSecAttrService as String] as? String
                self.data = attrs[kSecValueData as String] as? Data
                return errSecSuccess
            },
            copyMatching: { query in
                guard self.matches(query), let data = self.data else { return (errSecItemNotFound, nil) }
                return (errSecSuccess, data)
            },
            delete: { query in
                if self.failDeletion { return errSecIO }
                guard self.matches(query) else { return errSecItemNotFound }
                self.data = nil
                return errSecSuccess
            }
        )
    }
}
