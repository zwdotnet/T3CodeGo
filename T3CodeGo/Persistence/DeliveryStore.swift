import AgentAppCore
import Foundation
import SQLite3
import T3ClientCore

struct MessageDraft: Equatable, Sendable {
    let version: Int64
    let text: String
    let attachments: [MessageDispatch.Attachment]
    var hasContent: Bool { !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty }

    init(version: Int64, text: String, attachments: [MessageDispatch.Attachment] = []) {
        self.version = version
        self.text = text
        self.attachments = attachments
    }

    static let empty = MessageDraft(version: 0, text: "")
}

struct LocalDelivery: Identifiable, Sendable {
    let id: DeliveryScope
    let draft: MessageDraft
    let pending: [MessageDispatch]
    let launch: ThreadLaunch?
}

/// 可重建的阅读缓存和用户创建的数据分库。所有读写都在同一 actor 内同步完成。
actor DeliveryStore {
    private let file: URL
    private var connection: LocalSQLite?

    init(file: URL? = nil) {
        self.file = file ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(AgentAppIdentity.current.storageDirectoryName, isDirectory: true)
            .appendingPathComponent("delivery.sqlite3")
    }

    private func database() throws -> LocalSQLite {
        if let connection { return connection }
        let db = try LocalSQLite(file: file)
        try db.prepareDelivery()
        connection = db
        return db
    }

    private func key(_ scope: DeliveryScope) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(scope)
    }

    func load(_ scope: DeliveryScope) throws -> LocalDelivery {
        let db = try database()
        let identity = try key(scope)
        var draft = MessageDraft.empty
        try db.query("SELECT version, text FROM drafts WHERE scope = ?", [.blob(identity)]) { row in
            let version = sqlite3_column_int64(row, 0)
            let bytes = try db.data(row, 1)
            guard version >= 0, version < Int64.max, let text = String(data: bytes, encoding: .utf8) else {
                throw T3Error.storage
            }
            var attachments: [MessageDispatch.Attachment] = []
            try db.query("SELECT refs FROM draft_files WHERE scope = ? AND version = ?",
                         [.blob(identity), .integer(version)]) { files in
                attachments = try JSONDecoder().decode([MessageDispatch.Attachment].self, from: db.data(files, 0))
            }
            draft = MessageDraft(version: version, text: text, attachments: attachments)
        }
        var pending: [MessageDispatch] = []
        try db.query("SELECT message, payload FROM outbox WHERE scope = ? ORDER BY version", [.blob(identity)]) { row in
            let command = try JSONDecoder().decode(MessageDispatch.self, from: db.data(row, 1))
            guard command.threadId == scope.threadId, try db.data(row, 0) == Data(command.messageId.rawValue.utf8) else {
                throw T3Error.storage
            }
            pending.append(command)
        }
        var launch: ThreadLaunch?
        try db.query("SELECT payload FROM launches WHERE scope = ? AND length(payload) > 0", [.blob(identity)]) { row in
            launch = try JSONDecoder().decode(ThreadLaunch.self, from: db.data(row, 0))
            guard launch?.threadId == scope.threadId else { throw T3Error.storage }
        }
        return LocalDelivery(id: scope, draft: draft, pending: pending, launch: launch)
    }

    /// 移除电脑或重新配对后，旧数据仍可在本机查阅。发送入口始终使用当前授权的精确键。
    func allLocalRecords() throws -> [LocalDelivery] {
        let db = try database()
        var scopes: [DeliveryScope] = []
        try db.query("""
            SELECT scope FROM drafts WHERE length(text) > 0 UNION SELECT scope FROM outbox
            UNION SELECT scope FROM draft_files UNION SELECT scope FROM launches WHERE length(payload) > 0
            """) { row in
            scopes.append(try JSONDecoder().decode(DeliveryScope.self, from: db.data(row, 0)))
        }
        return try scopes.map(load)
    }

    func save(_ draft: MessageDraft, in scope: DeliveryScope) throws {
        guard draft.version > 0, draft.version < Int64.max else { throw T3Error.storage }
        let db = try database()
        let identity = try key(scope)
        try db.transaction { try write(draft, key: identity, db: db) }
    }

    private func write(_ draft: MessageDraft, key identity: Data, db: LocalSQLite) throws {
        try db.query("""
            INSERT INTO drafts(scope, version, text) VALUES (?, ?, ?)
            ON CONFLICT(scope) DO UPDATE SET version = excluded.version, text = excluded.text
            WHERE excluded.version > drafts.version
            """, [.blob(identity), .integer(draft.version), .blob(Data(draft.text.utf8))])
        guard db.changed else { return }
        try db.query("DELETE FROM draft_files WHERE scope = ?", [.blob(identity)])
        if !draft.attachments.isEmpty {
            try db.query("INSERT INTO draft_files(scope, version, refs) VALUES (?, ?, ?)", [
                .blob(identity), .integer(draft.version), .blob(try JSONEncoder().encode(draft.attachments))
            ])
        }
    }

    /// 先确保有可恢复的编辑版本。发件箱插入、消费版本推进和清空相应正文同成败。
    func enqueue(_ draft: MessageDraft, in scope: DeliveryScope,
                 mode: MessageDispatch.DispatchMode.Kind = .startImmediately) throws -> MessageDispatch {
        guard draft.hasContent else { throw T3Error.storage }
        try save(draft, in: scope)
        let db = try database()
        let identity = try key(scope)
        let command = MessageDispatch(commandId: CommandID(UUID().uuidString)!, threadId: scope.threadId,
                                      messageId: MessageID(UUID().uuidString)!, text: draft.text,
                                      attachments: draft.attachments, mode: mode)
        let payload = try JSONEncoder().encode(command)
        try db.transaction {
            let current = try load(scope).draft
            guard current.version > draft.version || current == draft else { throw T3Error.storage }
            try db.query("""
                INSERT INTO outbox(scope, version, message, payload)
                SELECT scope, ?1, ?2, ?3 FROM drafts
                WHERE scope = ?4 AND submitted < ?1 AND (version > ?1 OR (version = ?1 AND text = ?5))
                """, [.integer(draft.version), .blob(Data(command.messageId.rawValue.utf8)), .blob(payload),
                       .blob(identity), .blob(Data(draft.text.utf8))])
            guard db.changed else { throw T3Error.storage }
            try consume(draft.version, key: identity, db: db)
        }
        return command
    }

    private func consume(_ version: Int64, key identity: Data, db: LocalSQLite) throws {
        try db.query("DELETE FROM draft_files WHERE scope = ? AND version = ?", [.blob(identity), .integer(version)])
        // 保留版本水位，同版本和更早的异步写回均无法复活已提交草稿。
        try db.query("""
            UPDATE drafts SET submitted = ?1, text = CASE WHEN version = ?1 THEN X'' ELSE text END
            WHERE scope = ?2 AND submitted < ?1
            """, [.integer(version), .blob(identity)])
        guard db.changed else { throw T3Error.storage }
    }

    /// 同一授权的每个项目保留一个待创建目标，关闭输入面板后可继续编辑或核对。
    func newThreadScope(profile: ConnectionProfile, project: ProjectID) throws -> DeliveryScope {
        let db = try database()
        let owner = try JSONEncoder().encode([profile.id.uuidString, profile.environmentId, project.rawValue])
        let candidate = DeliveryScope(profile: profile, threadId: ThreadID(UUID().uuidString)!)
        try db.query("INSERT OR IGNORE INTO launches(owner, scope, payload) VALUES (?, ?, X'')",
                     [.blob(owner), .blob(try key(candidate))])
        var stored: DeliveryScope?
        try db.query("SELECT scope FROM launches WHERE owner = ?", [.blob(owner)]) { row in
            stored = try JSONDecoder().decode(DeliveryScope.self, from: db.data(row, 0))
        }
        guard let stored, stored.connectionId == profile.id, stored.environmentId == profile.environmentId else {
            throw T3Error.storage
        }
        return stored
    }

    /// 旧记录留在本机待核对列表。以 scope 对象作独立键，和项目的数组键不会冲突。
    func setAsideLaunch(_ command: ThreadLaunch, in scope: DeliveryScope, profile: ConnectionProfile) throws -> DeliveryScope {
        guard scope == DeliveryScope(profile: profile, threadId: command.threadId) else { throw T3Error.threadMismatch }
        let db = try database()
        let owner = try JSONEncoder().encode([profile.id.uuidString, profile.environmentId, command.projectId.rawValue])
        let next = DeliveryScope(profile: profile, threadId: ThreadID(UUID().uuidString)!)
        try db.transaction {
            guard try load(scope).launch == command else { throw T3Error.storage }
            try db.query("UPDATE launches SET owner = scope WHERE owner = ? AND scope = ?", [.blob(owner), .blob(try key(scope))])
            guard db.changed else { throw T3Error.storage }
            try db.query("INSERT INTO launches(owner, scope, payload) VALUES (?, ?, X'')", [.blob(owner), .blob(try key(next))])
        }
        return next
    }

    func commitLaunch(_ command: ThreadLaunch, in scope: DeliveryScope, draft: MessageDraft) throws {
        guard command.threadId == scope.threadId, command.initialMessage.text == draft.text,
              command.initialMessage.attachments == draft.attachments, draft.hasContent else { throw T3Error.storage }
        try save(draft, in: scope)
        let db = try database()
        let identity = try key(scope)
        let owner = try JSONEncoder().encode([scope.connectionId.uuidString, scope.environmentId, command.projectId.rawValue])
        try db.transaction {
            guard try load(scope).draft == draft else { throw T3Error.storage }
            try db.query("UPDATE launches SET payload = ? WHERE owner = ? AND scope = ? AND length(payload) = 0",
                         [.blob(try JSONEncoder().encode(command)), .blob(owner), .blob(identity)])
            guard db.changed else { throw T3Error.storage }
            try consume(draft.version, key: identity, db: db)
        }
    }

    func finishLaunch(_ command: ThreadLaunch, in scope: DeliveryScope, rejected: Bool = false) throws {
        let db = try database()
        let identity = try key(scope)
        try db.transaction {
            let record = try load(scope)
            guard record.launch == command else { throw T3Error.storage }
            if rejected {
                guard !record.draft.hasContent else { throw T3Error.storage }
                let message = command.initialMessage
                let restored = MessageDraft(version: record.draft.version + 1, text: message.text, attachments: message.attachments)
                try write(restored, key: identity, db: db)
                try db.query("UPDATE launches SET payload = X'' WHERE scope = ?", [.blob(identity)])
            } else {
                try db.query("DELETE FROM launches WHERE scope = ?", [.blob(identity)])
            }
            guard db.changed else { throw T3Error.storage }
        }
    }

    @discardableResult
    func confirm(_ id: MessageID, in scope: DeliveryScope) throws -> Bool {
        let db = try database()
        try db.query("DELETE FROM outbox WHERE scope = ? AND message = ?",
                     [.blob(try key(scope)), .blob(Data(id.rawValue.utf8))])
        return db.changed
    }

    #if DEBUG
    func limitToCurrentPagesForTesting() throws {
        // 在真实 SQLite 连接上触发 SQLITE_FULL，保留既有页面。
        let db = try database()
        var count: Int64 = 0
        try db.query("PRAGMA page_count") { count = sqlite3_column_int64($0, 0) }
        guard count > 0 else { throw T3Error.storage }
        try db.query("PRAGMA max_page_count = \(count)")
    }
    #endif
}

private extension LocalSQLite {
    func prepareDelivery() throws {
        switch try userVersion {
        case 0:
            try transaction {
                try query("""
                    CREATE TABLE drafts(scope BLOB PRIMARY KEY NOT NULL, version INTEGER NOT NULL,
                                        text BLOB NOT NULL, submitted INTEGER NOT NULL DEFAULT 0)
                    """)
                try query("""
                    CREATE TABLE outbox(scope BLOB NOT NULL, version INTEGER NOT NULL,
                                        message BLOB NOT NULL, payload BLOB NOT NULL,
                                        PRIMARY KEY(scope, version), UNIQUE(scope, message))
                    """)
                try query("PRAGMA user_version = 1")
            }
        case 1: break
        case 2: return
        default: throw T3Error.storage
        }
        try transaction {
            try query("""
                CREATE TABLE IF NOT EXISTS draft_files(scope BLOB PRIMARY KEY NOT NULL,
                                                       version INTEGER NOT NULL, refs BLOB NOT NULL)
                """)
            try query("""
                CREATE TABLE IF NOT EXISTS launches(owner BLOB PRIMARY KEY NOT NULL,
                                                    scope BLOB UNIQUE NOT NULL, payload BLOB NOT NULL)
                """)
            try query("PRAGMA user_version = 2")
        }
    }
}
