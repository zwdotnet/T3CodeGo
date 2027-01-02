import AgentAppCore
import Foundation
import SQLite3
import UIKit
import XCTest
@testable import T3ClientCore

final class CandidateStorageTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var cacheFile: URL { directory.appendingPathComponent("cache.sqlite3") }
    private let history = HistoryFixture()
    private let connection = UUID()

    override func setUp() {
        super.setUp()
        HostIdentity.configure()
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    private func count(_ sql: String, in db: LocalSQLite) throws -> Int64 {
        var value: Int64?
        try db.query(sql) { value = sqlite3_column_int64($0, 0) }
        return try XCTUnwrap(value)
    }

    func testMigrationRollsBackRepairsPartialColumnsAndRefusesNewerCache() throws {
        // 人工还原旧格式，在第三次 ALTER 时制造失败。构建 1–3 已使用 v2。
        _ = try CacheStartup.open(at: cacheFile)
        let db = try LocalSQLite(file: cacheFile)
        try db.query("INSERT INTO session_ui_state (server_id, session_id, oldest_cursor) VALUES ('s', 't', 'old')")
        try db.query("ALTER TABLE session_ui_state DROP COLUMN boundary_first_message_id")
        try db.query("ALTER TABLE session_ui_state DROP COLUMN boundary_verified")
        try db.query("ALTER TABLE bookmarked_messages DROP COLUMN history_row_id")
        try db.query("ALTER TABLE bookmarked_messages RENAME TO unavailable")
        try db.query("PRAGMA user_version = 1")
        XCTAssertThrowsError(try CacheStartup.open(at: cacheFile)) { XCTAssertEqual($0 as? T3Error, .storage) }
        XCTAssertEqual(try db.userVersion, 1)
        let boundaries = "SELECT count(*) FROM pragma_table_info('session_ui_state') WHERE name LIKE 'boundary_%'"
        XCTAssertEqual(try count(boundaries, in: db), 0)
        let original = "SELECT count(*) FROM session_ui_state WHERE server_id = 's' AND oldest_cursor = 'old'"
        XCTAssertEqual(try count(original, in: db), 1)
        try db.query("ALTER TABLE unavailable RENAME TO bookmarked_messages")
        try db.query("ALTER TABLE session_ui_state ADD COLUMN boundary_first_message_id TEXT")
        let migrated = try CacheStartup.open(at: cacheFile)
        XCTAssertEqual(try db.userVersion, 2)
        XCTAssertEqual(try count(boundaries, in: db), 2)
        XCTAssertEqual(migrated.loadSessionUIStateSync(serverId: "s", sessionId: "t")?.oldestCursor, "old")
        try db.query("ALTER TABLE bookmarked_messages DROP COLUMN history_row_id")
        _ = try CacheStartup.open(at: cacheFile)
        try db.query("SELECT history_row_id FROM bookmarked_messages LIMIT 0")
        try db.query("PRAGMA user_version = 99")
        XCTAssertThrowsError(try CacheStartup.open(at: cacheFile)) {
            guard case CacheStartup.Failure.newerVersion = $0 else { return XCTFail("应提示升级客户端") }
        }
        XCTAssertEqual(try db.userVersion, 99)
        XCTAssertEqual(try count(original, in: db), 1)
        print("M5_MIGRATION v1 rollback=1 partial=2 repair=2 newer=99 preserved=1")
    }

    func testPreviousOutboxKeepsDraftIDsAndDispatchModesAcrossUpgrade() async throws {
        let file = directory.appendingPathComponent("delivery.sqlite3")
        let profile = ConnectionProfile(id: connection, baseURL: try XCTUnwrap(URL(string: "https://desktop.example")),
                                        environmentId: "test", label: "Fixture", serverVersion: "test", requestedAccess: .interactive)
        let scope = DeliveryScope(profile: profile, threadId: ThreadID("t")!)
        // 直接写入旧版表和旧 JSON，避免新编码器与解码器同步变化掩盖兼容问题。
        let key = Data(#"{"connectionId":"\#(connection.uuidString)","environmentId":"test","threadId":"t"}"#.utf8)
        let draft = MessageDraft(version: 3, text: "next\n草稿")
        do {
            let db = try LocalSQLite(file: file)
            try db.query("""
                CREATE TABLE drafts(scope BLOB PRIMARY KEY NOT NULL, version INTEGER NOT NULL,
                                    text BLOB NOT NULL, submitted INTEGER NOT NULL DEFAULT 0)
                """)
            try db.query("""
                CREATE TABLE outbox(scope BLOB NOT NULL, version INTEGER NOT NULL, message BLOB NOT NULL,
                                    payload BLOB NOT NULL, PRIMARY KEY(scope, version), UNIQUE(scope, message))
                """)
            try db.query("PRAGMA user_version = 1")
            try db.query("INSERT INTO drafts VALUES (?, 3, ?, 2)", [.blob(key), .blob(Data(draft.text.utf8))])
            for version in 1...2 {
                let mode = version == 1 ? "start_immediately" : "queue_after_active"
                let queue = version == 1 ? "" : #""explicitQueue":true,"#
                let payload = Data(#"""
                {"type":"message.dispatch","threadId":"t","createdBy":"user","creationSource":"mobile",
                 "commandId":"c\#(version)","messageId":"m\#(version)","text":"fixture-\#(version)","attachments":[],
                 \#(queue)"dispatchMode":{"type":"\#(mode)"}}
                """#.utf8)
                try db.query("INSERT INTO outbox VALUES (?, ?, ?, ?)",
                             [.blob(key), .integer(Int64(version)), .blob(Data("m\(version)".utf8)), .blob(payload)])
            }
        }
        let store = DeliveryStore(file: file)
        let saved = try await store.load(scope)
        XCTAssertEqual(saved.draft, draft)
        XCTAssertEqual(saved.pending.map(\.commandId.rawValue), ["c1", "c2"])
        XCTAssertEqual(saved.pending.map(\.messageId.rawValue), ["m1", "m2"])
        XCTAssertEqual(saved.pending.map(\.dispatchMode.type), [.startImmediately, .queueAfterActive])
        XCTAssertEqual(saved.pending.map(\.explicitQueue), [nil, true])
        try await store.save(MessageDraft(version: 4, text: "updated"), in: scope)
        let db = try LocalSQLite(file: file)
        try db.query("PRAGMA user_version = 99")
        do {
            _ = try await DeliveryStore(file: file).load(scope)
            XCTFail("新版发件箱需要拒绝访问")
        } catch T3Error.storage {}
        XCTAssertEqual(try db.userVersion, 99)
        XCTAssertEqual(try count("SELECT count(*) FROM outbox", in: db), 2)
        // 撤销本测试的版本哨兵。没有改变旧表的结构。
        try db.query("PRAGMA user_version = 1")
        let reopened = try await DeliveryStore(file: file).load(scope)
        XCTAssertEqual(reopened.draft.text, "updated")
        XCTAssertEqual(reopened.pending, saved.pending)
    }

    func testNewThreadAndAttachmentIdentitiesSurviveInterruption() async throws {
        let file = directory.appendingPathComponent("delivery.sqlite3")
        let profile = ConnectionProfile(id: connection, baseURL: try XCTUnwrap(URL(string: "https://desktop.example")),
                                        environmentId: "test", label: "Fixture", serverVersion: "test", requestedAccess: .interactive)
        let db = DeliveryStore(file: file)
        let project = ProjectID("p")!
        let a = try await db.newThreadScope(profile: profile, project: project)
        let b = try await db.newThreadScope(profile: profile, project: ProjectID("other")!)
        XCTAssertNotEqual(a, b)
        let attachment = MessageDispatch.Attachment(type: .image, id: "pending-img", name: "test.png", mimeType: "image/png", sizeBytes: 36)
        let draft = MessageDraft(version: 1, text: "", attachments: [attachment])
        try await db.save(draft, in: a)
        let command = try ThreadLaunch(projectId: project, threadId: a.threadId, model: .init(instanceId: "test", model: "sample"),
                                       runtimeMode: .approvalRequired, interactionMode: .plan,
                                       text: draft.text, attachments: draft.attachments)
        try await db.commitLaunch(command, in: a, draft: draft)
        let reopened = DeliveryStore(file: file)
        let recovered = try await reopened.newThreadScope(profile: profile, project: project)
        let local = try await reopened.load(recovered)
        XCTAssertEqual(a, recovered)
        XCTAssertEqual(local.launch, command)
        XCTAssertFalse(local.draft.hasContent)
        XCTAssertTrue(local.pending.isEmpty)
        do {
            try await reopened.commitLaunch(command, in: a, draft: draft)
            XCTFail("不能重复消费首条消息")
        } catch T3Error.storage {}
        let another = try await reopened.setAsideLaunch(command, in: a, profile: profile)
        let old = try await db.load(a)
        XCTAssertEqual(old.launch, command)
        XCTAssertNotEqual(another.threadId, command.threadId)
        try await reopened.finishLaunch(command, in: a)
        let next = try await reopened.newThreadScope(profile: profile, project: project)
        XCTAssertEqual(next, another)
        XCTAssertNotEqual(next, a)

        try await reopened.save(draft, in: b)
        let pending = try await reopened.enqueue(draft, in: b, mode: .queueAfterActive)
        try await reopened.save(draft, in: b)
        let saved = try await db.load(b)
        XCTAssertEqual(saved.pending, [pending])
        XCTAssertEqual(saved.pending.first?.attachments, [attachment])
        XCTAssertFalse(saved.draft.hasContent)
        let records = try await db.allLocalRecords()
        XCTAssertEqual(records.map(\.id), [b])
    }

    private func listing() throws -> ThreadListing {
        try history.decode(["id": "t", "projectId": "p", "title": "Fixture", "status": "idle",
                            "updatedAt": "2026-12-29T00:00:00Z"])
    }

    @MainActor
    func testLaunchRestoresOnlyPresendFailuresAndReusesUncertainIdentity() async throws {
        let profile = ConnectionProfile(id: connection, baseURL: try XCTUnwrap(URL(string: "https://desktop.example")),
                                        environmentId: "test", label: "Fixture", serverVersion: "test", requestedAccess: .interactive)
        let storage = DeliveryStore(file: directory.appendingPathComponent("delivery.sqlite3"))
        let store = ComposerStore(storage: storage)
        let project = try XCTUnwrap(ProjectID("p"))
        let scope = try await storage.newThreadScope(profile: profile, project: project)
        let model = ThreadListing.Model(instanceId: "test", model: "fixture")
        store.select(scope)
        _ = try await store.localRecords()
        let file = MessageDispatch.Attachment(type: .image, id: "fixture", name: "demo.png", mimeType: "image/png", sizeBytes: 5)
        store.edit("fixture", in: scope)
        store.attach(file, in: scope)
        let invalid = await store.launch(project: project, model: model, runtime: .approvalRequired, interaction: .plan) { _, _ in
            throw T3Error.attachmentLimit
        }
        XCTAssertFalse(invalid)
        XCTAssertNil(store.pendingLaunch)
        XCTAssertEqual(store.draft.attachments, [file])
        store.removeAttachment(file.id, in: scope)
        let unconfirmed = await store.launch(project: project, model: model, runtime: .approvalRequired, interaction: .plan) { _, _ in
            throw T3Error.launchUnconfirmed
        }
        XCTAssertFalse(unconfirmed)
        let original = try XCTUnwrap(store.pendingLaunch)
        let reopened = ComposerStore(storage: storage)
        reopened.select(scope)
        _ = try await reopened.localRecords()
        XCTAssertEqual(reopened.pendingLaunch, original)
        let retry = await reopened.launch(project: project, model: model, runtime: .approvalRequired, interaction: .plan) { command, _ in
            XCTAssertEqual(command, original)
            throw T3Error.attachmentUnsupported
        }
        XCTAssertFalse(retry)
        XCTAssertEqual(reopened.pendingLaunch, original)
        let confirmed = await reopened.launch(project: project, model: model, runtime: .approvalRequired, interaction: .plan) { command, _ in
            XCTAssertEqual(command, original)
        }
        XCTAssertTrue(confirmed)
        let saved = try await storage.load(scope)
        XCTAssertNil(saved.launch)
    }

    func testRevocationBlocksRolledBackDeletionAndLateImageWrites() async throws {
        let db = try CacheStartup.open(at: cacheFile)
        let cache = ReadingCache(database: db, directory: directory)
        let thread = try listing()
        let other = UUID()
        let window = ReadingWindow(snapshot: try history.snapshot(41...50), position: .bottom)
        for id in [connection, other] { try await cache.save(window, for: id) }
        let sql = try LocalSQLite(file: cacheFile)
        try sql.query("CREATE TRIGGER block_purge BEFORE DELETE ON cached_messages BEGIN SELECT RAISE(ABORT,'test'); END")
        do { try await cache.discard(for: connection); XCTFail("应报告回滚") } catch T3Error.storage {}
        let reopened = ReadingCache(database: db, directory: directory)
        let hidden = await reopened.window(for: thread, connection: connection)
        let available = await reopened.window(for: thread, connection: other)
        XCTAssertNil(hidden)
        XCTAssertEqual(available?.rows, window.rows)
        try sql.query("DROP TRIGGER block_purge")
        try await reopened.retryDiscard(for: connection)
        XCTAssertNil(db.lastOpenedSessionIdSync(serverId: connection.uuidString))
        let images = DiskImageCache(directoryURL: directory.appendingPathComponent("test-images"))
        let old = DiskImageCache.cacheKey(for: "sample", namespace: connection)
        let kept = DiskImageCache.cacheKey(for: "sample", namespace: other)
        let thumbnail = UIImage()
        for key in [old, kept] {
            images.storeData(Data([1]), forKey: key)
            images.storeInMemory(thumbnail, forKey: key, maxPixelSize: 320)
        }
        XCTAssertTrue(images.invalidateSync(namespace: connection))
        images.storeData(Data([2]), forKey: old)
        images.storeInMemory(thumbnail, forKey: old, maxPixelSize: 320)
        images.flushSync()
        XCTAssertNil(images.cachedImage(forKey: old, maxPixelSize: 320))
        XCTAssertTrue(images.cachedImage(forKey: kept, maxPixelSize: 320) === thumbnail)
        XCTAssertFalse(images.hasDiskEntry(forKey: old))
        XCTAssertTrue(images.hasDiskEntry(forKey: kept))
    }

    func testPreviousCacheReopensAtCompleteBoundaryAndContinuesToFirstMessage() async throws {
        let latest = try history.snapshot(211...220)
        let anchor = ReadingPosition(pinned: false, anchor: "1:ti80")
        do {
            var timeline = ThreadTimeline(snapshot: latest)
            for first in [171, 131, 91, 51, 11] { try history.prepend(first...(first + 39), to: &timeline) }
            XCTAssertEqual(timeline.rows.count, 210)
            let previous = ReadingCache(database: LocalCacheDatabase(databaseURL: cacheFile))
            try await previous.save(ReadingWindow(timeline: timeline, position: anchor), for: connection)
            await previous.flush()
        }
        let cache = ReadingCache(database: try CacheStartup.open(at: cacheFile))
        let saved = await cache.window(for: try listing(), connection: connection)
        let window = try XCTUnwrap(saved)
        XCTAssertEqual(window.position, anchor)
        XCTAssertEqual(window.rows.compactMap { $0.messageId?.rawValue }, (51...220).map { "m\($0)" })
        XCTAssertEqual(window.historyCursor, "before-51")
        XCTAssertTrue(window.slice.verified)
        var timeline = ThreadTimeline(snapshot: latest, restoring: window.restorationSlice)
        XCTAssertEqual(timeline.nextPage?.cursor, "before-51")
        try history.prepend(11...50, to: &timeline)
        XCTAssertEqual(timeline.nextPage?.cursor, "before-11")
        try history.prepend(1...10, to: &timeline)
        let ids = timeline.rows.compactMap { $0.messageId?.rawValue }
        XCTAssertEqual(ids, (1...220).map { "m\($0)" })
        XCTAssertEqual(timeline.sequence, 700)
        XCTAssertNil(timeline.nextPage)
        print("M5_HISTORY disk=\(window.rows.count) range=51...220 anchor=1:ti80 cursor=before-51 count=\(ids.count) unique=\(Set(ids).count) sequence=\(timeline.sequence)")
    }

    func testNewSnapshotSeeksAnchorBeforeReplacingOfflineWindow() async throws {
        let cache = ReadingCache(database: try CacheStartup.open(at: cacheFile))
        let anchor = ReadingPosition(pinned: false, anchor: "1:ti80")
        let prior = ReadingWindow(snapshot: try history.snapshot(51...220), position: anchor)
        try await cache.save(prior, for: connection)
        var fresh = ThreadTimeline(snapshot: try history.snapshot(212...221, sequence: 701), restoring: prior.restorationSlice)
        for first in [172, 132, 92, 52] {
            XCTAssertTrue(prior.needsAnchor(in: fresh))
            XCTAssertEqual(fresh.historyCursor, "before-\(first + 40)")
            try history.prepend(first...(first + 39), to: &fresh)
        }
        let thread = try listing()
        let interrupted = await cache.window(for: thread, connection: connection)
        XCTAssertEqual(interrupted?.position, anchor)
        XCTAssertEqual(interrupted?.slice.sequence, 700)
        XCTAssertFalse(prior.needsAnchor(in: fresh))
        try await cache.save(ReadingWindow(timeline: fresh, position: prior.position), for: connection)
        let restored = await cache.window(for: thread, connection: connection)
        XCTAssertEqual(restored?.position, anchor)
        XCTAssertEqual(restored?.slice.sequence, 701)
        var deleted = ThreadTimeline(snapshot: try history.snapshot(2...10, sequence: 702))
        try history.prepend(1...1, to: &deleted)
        XCTAssertFalse(prior.needsAnchor(in: deleted))
        XCTAssertEqual(ReadingWindow(timeline: deleted, position: prior.position).position, .bottom)
    }

    func testReadingStateAndDeferredCommitFailuresPreserveOriginalSlice() async throws {
        let prior = ReadingWindow(snapshot: try history.snapshot(41...50), position: ReadingPosition(pinned: false, anchor: "1:ti43"))
        let next = ReadingWindow(snapshot: try history.snapshot(31...50), position: .bottom)
        let thread = try listing()
        let cache = ReadingCache(database: try CacheStartup.open(at: cacheFile))
        try await cache.save(prior, for: connection)
        let db = try LocalSQLite(file: cacheFile)
        try db.query("CREATE TABLE parent (id INTEGER PRIMARY KEY)")
        try db.query("CREATE TABLE child (id INTEGER REFERENCES parent(id) DEFERRABLE INITIALLY DEFERRED)")
        // 底座写连接启用了外键。第二个触发器只在 COMMIT 时产生外键错误。
        for fault in ["SELECT RAISE(ABORT, 'state')", "INSERT INTO child VALUES (1)"] {
            try db.query("CREATE TRIGGER fail_state AFTER INSERT ON session_ui_state BEGIN \(fault); END")
            do {
                try await cache.save(next, for: connection)
                XCTFail("必须报告事务失败")
            } catch T3Error.storage {}
            try db.query("DROP TRIGGER fail_state")
            let reopened = ReadingCache(database: try CacheStartup.open(at: cacheFile))
            let recovered = await reopened.window(for: thread, connection: connection)
            XCTAssertEqual(recovered?.rows, prior.rows)
            XCTAssertEqual(recovered?.historyCursor, prior.historyCursor)
            XCTAssertEqual(recovered?.position, prior.position)
        }
        try await cache.save(next, for: connection)
        let updated = await cache.window(for: thread, connection: connection)
        XCTAssertEqual(updated?.rows, next.rows)
        XCTAssertEqual(updated?.historyCursor, next.historyCursor)
        XCTAssertEqual(updated?.position, next.position)
    }
}
