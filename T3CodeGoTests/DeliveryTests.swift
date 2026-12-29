import Combine
import Foundation
import SQLite3
import XCTest
@testable import T3ClientCore

final class DeliveryTests: XCTestCase {
    @MainActor
    func testDoubleTapNextEditAndReceiptBeforeUserEvent() async throws {
        let fixture = try await DeliveryFixture()
        defer { fixture.cleanUp() }
        let store = fixture.composer
        let address = fixture.scope
        let accepted = expectation(description: "命令回包")
        let observer = store.$submitted.sink { if !$0.isEmpty { accepted.fulfill() } }
        defer { observer.cancel() }
        store.edit("  fixture\n", in: address)
        let original = store.draft
        store.submit(in: address)
        store.submit(in: address)
        store.edit("next", in: address)
        await fulfillment(of: [accepted], timeout: 3)
        let local = try await store.localRecords()
        let command = try XCTUnwrap(fixture.channel.sent.first)
        XCTAssertEqual(fixture.channel.sent.count, 1)
        XCTAssertEqual(command.text, original.text)
        XCTAssertNotEqual(command.messageId.rawValue, command.commandId.rawValue)
        XCTAssertEqual(store.draft.text, "next")
        XCTAssertEqual(local.first?.draft, store.draft)
        XCTAssertEqual(local.first?.pending, [command])
        XCTAssertNil(store.delivered)

        try await fixture.storage.save(original, in: address)
        do {
            _ = try await fixture.storage.enqueue(original, in: address)
            XCTFail("旧版本生成了第二条命令")
        } catch T3Error.storage {}
        for wrong in [fixture.address(connection: UUID()), fixture.address(environment: "other"), fixture.address(thread: "other")] {
            let removed = try await fixture.storage.confirm(command.messageId, in: wrong)
            XCTAssertFalse(removed)
        }
        try fixture.event(id: MessageID("same-text")!, role: "user", text: command.text)
        try fixture.event(id: command.messageId, role: "assistant", text: command.text)
        let stillPending = try await store.localRecords()
        XCTAssertEqual(stillPending.first?.pending, [command])
        try fixture.event(id: command.messageId, role: "user", text: "normalized")
        fixture.update()
        let confirmed = try await store.localRecords()
        XCTAssertEqual(store.delivered, command.messageId)
        XCTAssertEqual(confirmed.first?.draft.text, "next")
        XCTAssertEqual(confirmed.first?.pending, [])
        let removedAgain = try await fixture.storage.confirm(command.messageId, in: address)
        XCTAssertFalse(removedAgain)
    }

    @MainActor
    func testUserEventBeforeReceiptAndLateDraftWriteDoNotReopenDelivery() async throws {
        let fixture = try await DeliveryFixture()
        defer { fixture.cleanUp() }
        let store = fixture.composer
        let event = expectation(description: "事件先到")
        fixture.channel.beforeReturn = { [weak fixture] command in
            try fixture?.event(id: command.messageId, role: "user", text: command.text)
            event.fulfill()
        }
        store.edit("fixture", in: fixture.scope)
        let draft = store.draft
        store.submit(in: fixture.scope)
        await fulfillment(of: [event], timeout: 3)
        let records = try await store.localRecords()
        try await fixture.storage.save(draft, in: fixture.scope)
        let saved = try await fixture.storage.load(fixture.scope)
        XCTAssertTrue(records.isEmpty && saved.pending.isEmpty && saved.draft.text.isEmpty)
        XCTAssertEqual(saved.draft.version, draft.version)
        XCTAssertEqual(store.delivered, fixture.channel.sent.first?.messageId)
        XCTAssertTrue(store.submitted.isEmpty && store.pending.isEmpty)
        XCTAssertNil(store.sending)
    }

    @MainActor
    func testLockAndTransactionAbortRetainDraftWithoutSending() async throws {
        let fixture = try await DeliveryFixture()
        defer { fixture.cleanUp() }
        let store = fixture.composer
        store.edit("recoverable", in: fixture.scope)
        _ = try await store.localRecords()
        var other: OpaquePointer?
        XCTAssertEqual(sqlite3_open(fixture.file.path, &other), SQLITE_OK)
        defer { sqlite3_close(other) }
        XCTAssertEqual(sqlite3_exec(other, "BEGIN IMMEDIATE", nil, nil, nil), SQLITE_OK)
        store.submit(in: fixture.scope)
        _ = try await store.localRecords()
        XCTAssertTrue(store.storageIssue)
        XCTAssertEqual(store.draft.text, "recoverable")
        XCTAssertEqual(sqlite3_exec(other, "ROLLBACK", nil, nil, nil), SQLITE_OK)
        let trigger = """
            CREATE TRIGGER abort_after_insert BEFORE UPDATE OF submitted ON drafts
            BEGIN SELECT RAISE(ABORT, 'fixture'); END;
            """
        XCTAssertEqual(sqlite3_exec(other, trigger, nil, nil, nil), SQLITE_OK)
        store.retryStorage()
        store.submit(in: fixture.scope)
        _ = try await store.localRecords()
        XCTAssertTrue(store.storageIssue)
        let reopened = try await DeliveryStore(file: fixture.file).load(fixture.scope)
        XCTAssertEqual(reopened.draft.text, "recoverable")
        XCTAssertTrue(reopened.pending.isEmpty && fixture.channel.sent.isEmpty)
    }

    #if DEBUG
    @MainActor
    func testSQLiteFullWhileCreatingOutboxKeepsOriginalOnReopen() async throws {
        let fixture = try await DeliveryFixture()
        defer { fixture.cleanUp() }
        let store = fixture.composer
        store.edit(String(repeating: "z", count: 128 * 1024), in: fixture.scope)
        let original = store.draft
        _ = try await store.localRecords()
        try await fixture.storage.limitToCurrentPagesForTesting()
        store.submit(in: fixture.scope)
        _ = try await store.localRecords()
        let reopened = try await DeliveryStore(file: fixture.file).load(fixture.scope)
        XCTAssertTrue(store.storageIssue && store.draft == original && reopened.draft == original)
        XCTAssertTrue(reopened.pending.isEmpty && fixture.channel.sent.isEmpty)
    }
    #endif

    @MainActor
    func testSwitchAfterCommitRestartVerifyAndExplicitRetryReuseTheCommand() async throws {
        let fixture = try await DeliveryFixture()
        defer { fixture.cleanUp() }
        let store = fixture.composer
        store.edit("saved", in: fixture.scope)
        store.submit(in: fixture.scope)
        let next = fixture.address(connection: UUID())
        store.select(next)
        let records = try await store.localRecords()
        let command = try XCTUnwrap(records.first?.pending.first)
        XCTAssertEqual(records.first?.id, fixture.scope)
        XCTAssertTrue(store.draft.text.isEmpty && store.pending.isEmpty && fixture.channel.sent.isEmpty)
        store.disconnect(offline: true)
        store.edit("offline", in: next)
        let saved = try await store.localRecords()
        XCTAssertEqual(saved.first { $0.id == next }?.draft.text, "offline")

        let reopened = ComposerStore(storage: DeliveryStore(file: fixture.file))
        reopened.select(fixture.scope)
        reopened.update(fixture.timeline, in: fixture.scope, shell: fixture.shell, canOperate: false, channel: fixture.channel)
        _ = try await reopened.localRecords()
        XCTAssertEqual(reopened.pending, [command])
        XCTAssertFalse(reopened.canStart)
        XCTAssertTrue(fixture.channel.sent.isEmpty)
        reopened.update(fixture.timeline, in: fixture.scope, shell: fixture.shell, canOperate: true, channel: fixture.channel)
        reopened.retry(command.messageId)
        XCTAssertTrue(fixture.channel.sent.isEmpty)
        let checked = expectation(description: "核对后才允许重试")
        let accepted = expectation(description: "复用原命令")
        let review = reopened.$retryable.sink { if $0 == command.messageId { checked.fulfill() } }
        let receipt = reopened.$submitted.sink { if $0.contains(command.messageId) { accepted.fulfill() } }
        defer { review.cancel(); receipt.cancel() }
        reopened.verify(command.messageId)
        await fulfillment(of: [checked], timeout: 3)
        reopened.retry(command.messageId)
        reopened.retry(command.messageId)
        await fulfillment(of: [accepted], timeout: 3)
        XCTAssertEqual(fixture.channel.sent, [command])
        XCTAssertEqual(reopened.pending, [command])
    }
}

@MainActor
private final class CommandProbe: ConversationCommands {
    var sent: [MessageDispatch] = []
    var beforeReturn: ((MessageDispatch) throws -> Void)?

    func dispatch(_ message: MessageDispatch, scope: DeliveryScope, windowID: UUID) async throws -> DispatchResult {
        sent.append(message)
        try beforeReturn?(message)
        return .submitted(sequence: 1000)
    }
    func verify(_ id: MessageID, scope: DeliveryScope, windowID: UUID) async throws -> Bool { false }
    func interrupt(runId: RunID, scope: DeliveryScope, windowID: UUID) async throws { XCTFail("发送不会中断运行") }
}

@MainActor
private final class DeliveryFixture {
    let file: URL
    let storage: DeliveryStore
    let channel = CommandProbe()
    let composer: ComposerStore
    let connection = UUID()
    let shell: ShellSnapshot
    var timeline: ThreadTimeline
    var scope: DeliveryScope { address() }

    init() async throws {
        HostIdentity.configure()
        file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("delivery.sqlite3")
        storage = DeliveryStore(file: file)
        composer = ComposerStore(storage: storage)
        shell = try JSONDecoder().decode(ShellSnapshot.self, from: Data(#"""
        {"snapshotSequence":10,"projects":[{"id":"p1","title":"Project","workspaceRoot":"/project"}],"archivedThreads":[],
         "threads":[{"id":"t1","projectId":"p1","title":"Thread","status":"idle","updatedAt":"2026-01-01T00:00:00Z"}]}
        """#.utf8))
        let snapshot = try JSONDecoder().decode(ThreadBoundedSnapshot.self, from: Data(#"""
        {"snapshotSequence":5,"historyCursor":null,"hasMoreHistory":false,"latestLocalTurnOrdinal":null,
         "projection":{"thread":{"id":"t1","projectId":"p1","title":"Thread"},"messages":[],"visibleTurnItems":[]}}
        """#.utf8))
        timeline = ThreadTimeline(snapshot: snapshot)
        try timeline.apply(.synchronized)
        composer.select(scope)
        update()
        _ = try await composer.localRecords()
    }

    func address(connection: UUID? = nil, environment: String = "a", thread: String = "t1") -> DeliveryScope {
        let profile = ConnectionProfile(id: connection ?? self.connection, baseURL: URL(string: "https://desktop.example")!,
                                        environmentId: environment, label: "Fixture", serverVersion: "test", requestedAccess: .interactive)
        return DeliveryScope(profile: profile, threadId: ThreadID(thread)!)
    }

    func event(id: MessageID, role: String, text: String) throws {
        let payload: [String: Any] = ["id": id.rawValue, "threadId": "t1", "role": role, "text": text, "streaming": false]
        let message = try JSONDecoder().decode(ThreadMessage.self, from: JSONSerialization.data(withJSONObject: payload))
        try timeline.apply(.event(timeline.sequence + 1, timeline.threadId, .message(message)))
        update()
    }

    func update() {
        composer.update(timeline, in: scope, shell: shell, canOperate: true, channel: channel)
    }

    func cleanUp() { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
}
