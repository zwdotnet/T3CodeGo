import AgentAppCore
import Foundation
import T3ClientCore
import XCTest

final class ReadingCacheTests: XCTestCase {
    func testReopenSelectionAndReadingAnchorAfterInterruptedRefresh() async throws {
        HostIdentity.configure()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let dbURL = directory.appendingPathComponent("reading.sqlite3")
        let connection = UUID()
        let shellData = Data(#"""
        {"projects":[{"id":"project-v2","title":"Workspace","workspaceRoot":"/workspace"}],
         "threads":[{"id":"thread-v2","projectId":"project-v2","title":"Conversation","status":"idle",
                     "updatedAt":"2026-12-29T00:00:00Z"}],"archivedThreads":[],"snapshotSequence":20}
        """#.utf8)
        let shell = try JSONDecoder().decode(ShellSnapshot.self, from: shellData)
        let listing = try XCTUnwrap(shell.threads.first)
        let workspace = CachedWorkspace(snapshot: shell, projectId: listing.projectId, threadId: listing.id)
        let url = try XCTUnwrap(Bundle(for: ReadingCacheTests.self).url(forResource: "v2-thread-bounded-snapshot",
                                                                      withExtension: "json"))
        let snapshot = try JSONDecoder().decode(ThreadBoundedSnapshot.self, from: Data(contentsOf: url))
        let initial = ReadingWindow(snapshot: snapshot, position: .bottom)
        let anchor = try XCTUnwrap(initial.rows.first?.id)
        let reading = ReadingPosition(pinned: false, anchor: anchor)
        do {
            let database = LocalCacheDatabase(databaseURL: dbURL)
            let cache = ReadingCache(database: database)
            try await cache.save(workspace, for: connection)
            try await cache.save(initial, for: connection)
            await cache.record(reading, for: initial, connection: connection)
            database.flushSync()
            database.simulateInsertFailureAtRowIndex = 1
            do {
                try await cache.save(ReadingWindow(snapshot: snapshot, position: .bottom), for: connection)
                XCTFail("缓存写入中断必须报告失败")
            } catch T3Error.storage {}
        }
        let reopened = ReadingCache(database: LocalCacheDatabase(databaseURL: dbURL))
        let selected = await reopened.workspace(for: connection)
        let restored = await reopened.window(for: listing, connection: connection)
        let unrelated = await reopened.window(for: listing, connection: UUID())
        XCTAssertEqual(selected, workspace)
        XCTAssertEqual(restored?.position, reading)
        XCTAssertEqual(restored?.rows, initial.rows)
        XCTAssertEqual(restored?.historyCursor, initial.historyCursor)
        XCTAssertNil(unrelated)
    }
}
