import AgentAppCore
import Foundation
import T3ClientCore

struct KeychainCredentialVault: CredentialVault {
    private func account(_ id: UUID) -> String {
        AgentAppIdentity.current.keychainSecretPrefix + "." + id.uuidString
    }

    func read(for id: UUID) throws -> Data? {
        guard let raw = KeychainStore.load(forKey: account(id)) else { return nil }
        guard let data = Data(base64Encoded: raw) else { throw T3Error.keychain }
        return data
    }

    func save(_ data: Data, for id: UUID) throws {
        guard KeychainStore.save(data.base64EncodedString(), forKey: account(id)) else { throw T3Error.keychain }
    }

    func remove(for id: UUID) throws {
        guard KeychainStore.delete(forKey: account(id)) else { throw T3Error.keychain }
    }
}

struct ConnectionDirectory: Codable {
    var profiles: [ConnectionProfile] = []
    var selected: UUID?
    var retired: [UUID] = []
    var active: ConnectionProfile? { profiles.first { $0.id == selected } }
}

/// 目录文件只有非敏感元数据。新授权的密钥和旧授权的清理都能在意外退出后恢复。
actor ConnectionStorage {
    private let file: URL
    private let vault: any CredentialVault
    private let database: LocalCacheDatabase

    init(vault: any CredentialVault, database: LocalCacheDatabase, directory: URL? = nil) {
        let root = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(AgentAppIdentity.current.storageDirectoryName, isDirectory: true)
        file = root.appendingPathComponent("connections-v1.json")
        self.vault = vault
        self.database = database
    }

    func restore() throws -> ConnectionDirectory {
        // 旧版图片文件名仅有摘要，无法从中归属连接。仅迁移时淘汰这些可重建的旧图。
        let migrated = "images.namespaced.v1"
        if !UserDefaults.standard.bool(forKey: migrated), DiskImageCache.shared.removeUnscopedFilesSync() {
            UserDefaults.standard.set(true, forKey: migrated)
        }
        guard FileManager.default.fileExists(atPath: file.path) else { return ConnectionDirectory() }
        guard let data = try? Data(contentsOf: file),
              let directory = try? JSONDecoder().decode(ConnectionDirectory.self, from: data) else { throw T3Error.storage }
        let ids = Set(directory.profiles.map(\.id))
        guard ids.count == directory.profiles.count, ids.isDisjoint(with: directory.retired),
              directory.selected == nil || directory.active != nil else { throw T3Error.storage }
        return clean(directory)
    }

    func install(_ authorization: AuthorizedConnection, replacing oldID: UUID?) throws -> ConnectionDirectory {
        var directory = try restore()
        let profile = authorization.profile
        if let oldID, !directory.profiles.contains(where: { $0.id == oldID }) { throw T3Error.environmentChanged }
        guard !directory.profiles.contains(where: { $0.id == profile.id || ($0.baseURL == profile.baseURL && $0.id != oldID) })
        else { throw T3Error.environmentChanged }

        // 先记录准备写入的命名空间。只有密钥与新目录均成功落盘，才允许切换。
        var pending = directory
        pending.retired.append(profile.id)
        try write(pending)
        do {
            try authorization.persist(in: vault)
            if let oldID {
                directory.profiles.removeAll { $0.id == oldID }
                directory.retired.append(oldID)
            }
            directory.profiles.append(profile)
            directory.selected = profile.id
            try write(directory)
        } catch {
            // 目录仍指向上一份有效授权。失败的清理记录留给下次启动。
            _ = clean(pending)
            throw error
        }
        return clean(directory)
    }

    func select(_ id: UUID) throws -> ConnectionDirectory {
        var directory = try restore()
        guard directory.profiles.contains(where: { $0.id == id }) else { throw T3Error.environmentChanged }
        directory.selected = id
        try write(directory)
        return directory
    }

    func remove(_ id: UUID) throws -> ConnectionDirectory {
        var directory = try restore()
        guard directory.profiles.contains(where: { $0.id == id }) else { return directory }
        directory.profiles.removeAll { $0.id == id }
        if directory.selected == id { directory.selected = directory.profiles.first?.id }
        directory.retired.append(id)
        try write(directory)
        return clean(directory)
    }

    private func write(_ directory: ConnectionDirectory) throws {
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(directory).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            throw T3Error.storage
        }
    }

    private func clean(_ directory: ConnectionDirectory) -> ConnectionDirectory {
        guard !directory.retired.isEmpty else { return directory }
        var updated = directory
        updated.retired = directory.retired.filter { id in
            let server = id.uuidString
            UserDefaults.standard.removeObject(forKey: "review.origins." + server)
            UserDefaults.standard.removeObject(forKey: "files.allowed." + server)
            let imagesRemoved = DiskImageCache.shared.invalidateSync(namespace: id)
            let rowsRemoved = database.deleteServerSync(serverId: server)
            do {
                try vault.remove(for: id)
                guard imagesRemoved && rowsRemoved else { return true }
                UserDefaults.standard.removeObject(forKey: "cache.revoked." + server)
                let marker = file.deletingLastPathComponent().appendingPathComponent("purge-" + server)
                if FileManager.default.fileExists(atPath: marker.path) { try FileManager.default.removeItem(at: marker) }
                return false
            } catch { return true }
        }
        // 若目录更新失败，下次启动可安全重复定点清理。
        if updated.retired != directory.retired { try? write(updated) }
        return updated
    }
}
