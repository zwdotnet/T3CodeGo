import Foundation
@testable import T3ClientCore
import XCTest

final class NotificationTests: XCTestCase {
    private func shell(_ status: String, pending: String = "null", extra: String = "") throws -> ShellSnapshot {
        let body = #"""
        {"snapshotSequence":5,"projects":[{"id":"p1","title":"Project","workspaceRoot":"/project"}],"archivedThreads":[],
         "threads":[{"id":"t1","projectId":"p1","title":"Fixture","status":"\#(status)","latestRunId":"r",
         "updatedAt":"2026-01-01T00:00:00Z","pendingRuntimeRequest":\#(pending)\#(extra)}]}
        """#
        return try JSONDecoder().decode(ShellSnapshot.self, from: Data(body.utf8))
    }

    func testBackgroundRequestReplacementAndUnreadCompletion() throws {
        let running = try shell("running")
        let waiting = try shell("waiting", pending: #"{"kind":"command","id":"req"}"#)
        let row = try XCTUnwrap(waiting.threads.first)
        let summary = try XCTUnwrap(row.pendingRuntimeRequest)
        XCTAssertEqual(waiting.notificationChanges(since: running), [.pending(row, summary)])
        XCTAssertTrue(waiting.notificationChanges(since: waiting).isEmpty)
        let question = try shell("waiting", pending: #"{"kind":"user_input","id":"next"}"#)
        let other = try XCTUnwrap(question.threads.first)
        let input = try XCTUnwrap(other.pendingRuntimeRequest)
        XCTAssertEqual(question.notificationChanges(since: waiting), [.clear(row.id, "req"), .pending(other, input)])
        let done = try shell("completed")
        XCTAssertEqual(done.notificationChanges(since: question), [.clear(row.id, "next"), .completed(row.id)])
        XCTAssertTrue(done.notificationChanges(since: done).isEmpty)
        let visited = try shell("completed", extra: #", "lastVisitedAt":"2026-01-01T00:00:01Z""#)
        XCTAssertTrue(visited.notificationChanges(since: running).isEmpty)
        let child = try shell("completed", extra: #", "lineage":{"relationshipToParent":"subagent"}"#)
        XCTAssertTrue(child.notificationChanges(since: running).isEmpty)
        let legacy = try shell("waiting", pending: #"{"kind":"command"}"#)
        XCTAssertTrue(legacy.threads[0].waitingForInput)
        XCTAssertNil(legacy.threads[0].pendingRuntimeRequest?.id)
    }

    func testQuickDecisionChecksVersionAndDesktopResolutionBeforeWriting() async throws {
        let host = InteractionHost()
        await host.base.set(.device)
        let vault = TestVault()
        let service = T3Service(transport: host, proofs: TestProofs(), now: { Date(timeIntervalSince1970: 100) })
        let link = try PairingLink("https://desktop.example/office/pair#token=" + UUID().uuidString)
        let authorization = try await service.authorize(service.inspect(link), access: .interactive)
        try authorization.persist(in: vault)
        let session = EnvironmentSession(profile: authorization.profile, vault: vault, service: service)
        let waiting = try shell("waiting", pending: #"{"kind":"command","id":"req"}"#)
        let listing = try XCTUnwrap(waiting.threads.first)
        let summary = try XCTUnwrap(listing.pendingRuntimeRequest)
        let timeline = ThreadTimeline(snapshot: try await session.thread(listing).snapshot)
        let request = try XCTUnwrap(timeline.pendingRequests.first)
        let scope = DeliveryScope(profile: session.profile, threadId: listing.id)
        let approval = try XCTUnwrap(NotificationApproval(scope: scope, summary: summary, request: request, canOperate: true))
        XCTAssertEqual(approval.choices, ["once", "session", "deny"])
        XCTAssertNil(NotificationApproval(scope: scope, summary: summary, request: request, canOperate: false))
        XCTAssertNil(approval.decision("always", matching: approval.revision))
        XCTAssertNil(approval.decision("once", matching: "stale"))
        let command = try XCTUnwrap(approval.decision("once", matching: approval.revision))
        let encoded = try JSONEncoder().encode(command)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: String])
        XCTAssertEqual(payload["decision"], "accept")
        XCTAssertEqual(payload["requestId"], "req")
        XCTAssertNil(payload["notificationRequest"])
        XCTAssertFalse(timeline.matches(command, in: try shell("running")))

        let workspace = LiveWorkspace(session: session, shell: waiting, timeline: timeline) { _ in SubscriptionOnlySocket() }
        let ready = expectation(description: "订阅就绪")
        let listener = Task {
            try await workspace.run { update in
                if update.phase == .synchronized && update.timeline?.interactionRevision == 0 { ready.fulfill() }
            }
        }
        defer { listener.cancel() }
        await fulfillment(of: [ready], timeout: 3)
        // 手机尚未收到解决事件。桌面先答后，首窗已无目标，详情才包含 resolved。
        await host.desktopActs()
        do {
            try await workspace.perform(command, scope: scope, windowID: timeline.windowID)
            XCTFail("已处理的请求不能再次发送")
        } catch T3Error.requestChanged {}
        let reads = await host.details
        XCTAssertEqual(reads, 1)
    }
}
