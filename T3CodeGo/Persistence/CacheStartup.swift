import AgentAppCore
import Foundation
import T3ClientCore

/// 在底座打开缓存前处理旧版格式，避免单条 ALTER 失败后仍写入新版版本号。
enum CacheStartup {
    enum Failure: Error { case newerVersion }

    static func open() throws -> LocalCacheDatabase {
        AgentAppIdentity.markStorageInitialized()
        let root = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                               appropriateFor: nil, create: true)
        let folder = root.appendingPathComponent(AgentAppIdentity.current.storageDirectoryName, isDirectory: true)
        return try open(at: folder.appendingPathComponent("cache.sqlite3"))
    }

    static func open(at file: URL) throws -> LocalCacheDatabase {
        let db = try LocalSQLite(file: file)
        let version = try db.userVersion
        guard version <= LocalCacheDatabase.schemaVersion else { throw Failure.newerVersion }
        switch version {
        case 0:
            // 只有空库交给底座建表。格式未知时保留原文件。
            try db.query("SELECT 1 FROM sqlite_master WHERE type = 'table' LIMIT 1") { _ in throw T3Error.storage }
        case 1, 2:
            let missing = try missingColumns(in: db)
            if version == 1 || !missing.isEmpty {
                try db.transaction {
                    guard try db.userVersion == version else { throw T3Error.storage }
                    for sql in missing { try db.query(sql) }
                    try validate(db)
                    try db.query("PRAGMA user_version = 2")
                }
            }
        default: throw T3Error.storage
        }
        let cache = LocalCacheDatabase(databaseURL: file)
        guard try db.userVersion == LocalCacheDatabase.schemaVersion else { throw T3Error.storage }
        try validate(db)
        return cache
    }

    private static func missingColumns(in db: LocalSQLite) throws -> [String] {
        // 兼容旧迁移只落下部分列的文件。表名和列定义均来自固定的 v2 底座。
        let columns = [
            ("session_ui_state", "boundary_first_message_id", "TEXT"),
            ("session_ui_state", "boundary_verified", "INTEGER NOT NULL DEFAULT 0"),
            ("bookmarked_messages", "history_row_id", "INTEGER")
        ]
        var statements: [String] = []
        for (table, name, definition) in columns {
            var found = false
            try db.query("SELECT 1 FROM pragma_table_info('\(table)') WHERE name = '\(name)'") { _ in found = true }
            if !found { statements.append("ALTER TABLE \(table) ADD COLUMN \(name) \(definition)") }
        }
        return statements
    }

    private static func validate(_ db: LocalSQLite) throws {
        try db.query("SELECT server_id, session_id, archived, sort_ts, payload_json, updated_at FROM cached_sessions LIMIT 0")
        try db.query("SELECT server_id, session_id, seq_order, message_id, payload_json FROM cached_messages LIMIT 0")
        try db.query("""
            SELECT server_id, session_id, last_opened_at, is_pinned_to_bottom, anchor_message_id, oldest_cursor,
                   has_more_remote, loaded_remote_rows, last_synced_at, boundary_first_message_id, boundary_verified
            FROM session_ui_state LIMIT 0
            """)
        try db.query("SELECT history_row_id FROM bookmarked_messages LIMIT 0")
    }
}
