import Foundation
import SQLite3
import T3ClientCore

/// 单个调用方持有连接。准备、写入和提交失败时在同一连接上回滚事务。
final class LocalSQLite {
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
    }

    var userVersion: Int64 {
        get throws {
            var value: Int64?
            try query("PRAGMA user_version") { value = sqlite3_column_int64($0, 0) }
            guard let value else { throw T3Error.storage }
            return value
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
