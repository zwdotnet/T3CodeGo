import AgentAppCore
import Foundation
import SQLite3
import T3ClientCore

struct MessageDraft: Equatable, Sendable {
    let version: Int64
    let text: String
    static let empty = MessageDraft(version: 0, text: "")
}

struct LocalDelivery: Identifiable, Sendable {
    let id: DeliveryScope
    let draft: MessageDraft
    let pending: [MessageDispatch]
}

/// 可重建的阅读缓存和用户创建的数据分库。所有读写都在同一 actor 内同步完成。
actor DeliveryStore {
    private let file: URL
    private var connection: DeliveryDatabase?

    init(file: URL? = nil) {
        self.file = file ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(AgentAppIdentity.current.storageDirectoryName, isDirectory: true)
            .appendingPathComponent("delivery.sqlite3")
    }

    private func database() throws -> DeliveryDatabase {
        if let connection { return connection }
        let db = try DeliveryDatabase(file: file)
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
            draft = MessageDraft(version: version, text: text)
        }
        var pending: [MessageDispatch] = []
        try db.query("SELECT message, payload FROM outbox WHERE scope = ? ORDER BY version", [.blob(identity)]) { row in
            let command = try JSONDecoder().decode(MessageDispatch.self, from: db.data(row, 1))
            guard command.threadId == scope.threadId, try db.data(row, 0) == Data(command.messageId.rawValue.utf8) else {
                throw T3Error.storage
            }
            pending.append(command)
        }
        return LocalDelivery(id: scope, draft: draft, pending: pending)
    }

    /// 移除电脑或重新配对后，旧数据仍可在本机查阅。发送入口始终使用当前授权的精确键。
    func allLocalRecords() throws -> [LocalDelivery] {
        let db = try database()
        var scopes: [DeliveryScope] = []
        try db.query("SELECT scope FROM drafts WHERE length(text) > 0 UNION SELECT scope FROM outbox") { row in
            scopes.append(try JSONDecoder().decode(DeliveryScope.self, from: db.data(row, 0)))
        }
        return try scopes.map(load)
    }

    func save(_ draft: MessageDraft, in scope: DeliveryScope) throws {
        guard draft.version > 0, draft.version < Int64.max else { throw T3Error.storage }
        let db = try database()
        try db.query("""
            INSERT INTO drafts(scope, version, text) VALUES (?, ?, ?)
            ON CONFLICT(scope) DO UPDATE SET version = excluded.version, text = excluded.text
            WHERE excluded.version > drafts.version
            """, [.blob(try key(scope)), .integer(draft.version), .blob(Data(draft.text.utf8))])
    }

    /// 先确保有可恢复的编辑版本。发件箱插入、消费版本推进和清空相应正文同成败。
    func enqueue(_ draft: MessageDraft, in scope: DeliveryScope,
                 mode: MessageDispatch.DispatchMode.Kind = .startImmediately) throws -> MessageDispatch {
        guard !draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw T3Error.storage }
        try save(draft, in: scope)
        let db = try database()
        let identity = try key(scope)
        let command = MessageDispatch(commandId: CommandID(UUID().uuidString)!, threadId: scope.threadId,
                                      messageId: MessageID(UUID().uuidString)!, text: draft.text, mode: mode)
        let payload = try JSONEncoder().encode(command)
        try db.transaction {
            try db.query("""
                INSERT INTO outbox(scope, version, message, payload)
                SELECT scope, ?1, ?2, ?3 FROM drafts
                WHERE scope = ?4 AND submitted < ?1 AND (version > ?1 OR (version = ?1 AND text = ?5))
                """, [.integer(draft.version), .blob(Data(command.messageId.rawValue.utf8)), .blob(payload),
                       .blob(identity), .blob(Data(draft.text.utf8))])
            guard db.changed else { throw T3Error.storage }
            // 保留版本水位，同版本和更早的异步写回均无法复活已提交草稿。
            try db.query("""
                UPDATE drafts SET submitted = ?1, text = CASE WHEN version = ?1 THEN X'' ELSE text END
                WHERE scope = ?2
                """, [.integer(draft.version), .blob(identity)])
            guard db.changed else { throw T3Error.storage }
        }
        return command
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

private final class DeliveryDatabase {
    enum Value { case integer(Int64), blob(Data) }
    private let handle: OpaquePointer
    var changed: Bool { sqlite3_changes(handle) == 1 }

    init(file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        var pointer: OpaquePointer?
        guard sqlite3_open_v2(file.path, &pointer, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK,
              let opened = pointer else {
            sqlite3_close(pointer)
            throw T3Error.storage
        }
        handle = opened
        sqlite3_busy_timeout(handle, 300)
        var version: Int64 = -1
        try query("PRAGMA user_version") { version = sqlite3_column_int64($0, 0) }
        switch version {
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
        default: throw T3Error.storage
        }
    }

    deinit { sqlite3_close(handle) }

    func transaction(_ operation: () throws -> Void) throws {
        try query("BEGIN IMMEDIATE")
        do {
            try operation()
            try query("COMMIT")
        } catch {
            if sqlite3_get_autocommit(handle) == 0 { try query("ROLLBACK") }
            throw error
        }
    }

    func query(_ sql: String, _ arguments: [Value] = [], row: (OpaquePointer) throws -> Void = { _ in }) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw T3Error.storage
        }
        defer { sqlite3_finalize(statement) }
        for (offset, argument) in arguments.enumerated() {
            let index = Int32(offset + 1)
            let code: Int32
            switch argument {
            case .integer(let value): code = sqlite3_bind_int64(statement, index, value)
            case .blob(let bytes) where bytes.isEmpty: code = sqlite3_bind_zeroblob(statement, index, 0)
            case .blob(let bytes):
                code = bytes.withUnsafeBytes { buffer in
                    sqlite3_bind_blob64(statement, index, buffer.baseAddress, UInt64(buffer.count),
                                        unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                }
            }
            guard code == SQLITE_OK else { throw T3Error.storage }
        }
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: try row(statement)
            case SQLITE_DONE: return
            default: throw T3Error.storage
            }
        }
    }

    func data(_ row: OpaquePointer, _ column: Int32) throws -> Data {
        guard sqlite3_column_type(row, column) == SQLITE_BLOB else { throw T3Error.storage }
        let count = Int(sqlite3_column_bytes(row, column))
        if count == 0 { return Data() }
        guard let buffer = sqlite3_column_blob(row, column) else { throw T3Error.storage }
        return Data(bytes: buffer, count: count)
    }
}
