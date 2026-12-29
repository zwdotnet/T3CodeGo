import AgentAppCore
import CryptoKit
import Foundation

/// T03 自检专用。保留固定的非连接命名空间，以便进程中断或卸载后也能单独清理。
actor StorageCheck {
    enum Status: Equatable {
        case empty
        case verified
        case incomplete
    }

    private struct Marker: Codable, Equatable {
        let configurationID: UUID
        let fingerprint: Data

        init(configurationID: UUID, secret: String) {
            self.configurationID = configurationID
            fingerprint = Data(SHA256.hash(data: Data(secret.utf8)))
        }
    }

    private let database: LocalCacheDatabase
    private let defaults: UserDefaults
    private let scope = "dev.t3codego.storage-check"
    private let account: String

    init(database: LocalCacheDatabase, defaults: UserDefaults) {
        self.database = database
        self.defaults = defaults
        account = AgentAppIdentity.current.keychainSecretPrefix + ".storage-check"
    }

    func inspect() -> Status {
        let configuration = defaults.object(forKey: scope)
        let secret = KeychainStore.load(forKey: account)
        let cached = database.loadSessionsSync(Marker.self, serverId: scope, archived: false)
        if configuration == nil, secret == nil, cached.isEmpty { return .empty }
        guard let configuration = configuration as? String, let id = UUID(uuidString: configuration), let secret,
              cached == [Marker(configurationID: id, secret: secret)] else { return .incomplete }
        return .verified
    }

    func create() -> Status {
        let existing = inspect()
        guard existing == .empty else { return existing }
        let id = UUID()
        let secret = UUID().uuidString
        let marker = Marker(configurationID: id, secret: secret)
        database.upsertSession(id: id.uuidString, sortTimestamp: Date().timeIntervalSince1970,
                               value: marker, serverId: scope, archived: false)
        // 在同一串行队列读回已提交的记录，写入失败时不会留下新的密钥或配置。
        let persisted = database.loadSessionsSync(Marker.self, serverId: scope, archived: false)
        guard persisted == [marker] else { return .incomplete }
        guard KeychainStore.save(secret, forKey: account) else {
            database.deleteServer(serverId: scope)
            database.flushSync()
            return .incomplete
        }
        defaults.set(id.uuidString, forKey: scope)
        guard inspect() == .verified else { return .incomplete }
        AppLogger.shared.info("StorageCheck", "本机测试配置已核对")
        return .verified
    }

    func remove() -> Status {
        guard KeychainStore.delete(forKey: account) else { return .incomplete }
        database.deleteServer(serverId: scope)
        defaults.removeObject(forKey: scope)
        guard inspect() == .empty else { return .incomplete }
        AppLogger.shared.info("StorageCheck", "已移除本机测试配置")
        return .empty
    }
}
