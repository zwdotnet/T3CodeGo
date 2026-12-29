import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import T3ClientCore

final class M3Tests: XCTestCase {
    func testReceiptsUseIndependentRoutesAndCannotAdvanceEitherSubscription() throws {
        var routes = RPCSubscriptions()
        let thread = ThreadID("t1")!
        let send = MessageDispatch(commandId: CommandID("send")!, threadId: thread,
                                   messageId: MessageID("m")!, text: "fixture")
        let stop = RunInterrupt(commandId: CommandID("stop")!, threadId: thread, runId: RunID("r1")!)
        _ = try routes.start(.shell, SubscribeShell(afterSequence: 15))
        _ = try routes.start(.thread, SubscribeThread(threadId: thread))
        _ = try routes.start(.command(send.commandId), send)
        let encoded = try routes.start(.command(stop.commandId), stop)
        let request = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(request["payload"] as? [String: String],
                       ["type": "run.interrupt", "threadId": "t1", "runId": "r1", "commandId": "stop"])
        XCTAssertThrowsError(try routes.start(.command(send.commandId), send))
        let denied = Data(#"{"_tag":"Exit","requestId":"4","exit":{"_tag":"Failure","cause":[{"error":{"reason":"scope_not_granted"}}]}}"#.utf8)
        guard case .receipt(let stopped, .failure(.operateDenied)) = try routes.decode(denied) else {
            return XCTFail("拒绝写入应返回给该命令")
        }
        XCTAssertEqual(stopped, stop.commandId)
        let empty = Data(#"{"_tag":"Exit","requestId":"3","exit":{"_tag":"Success","value":{}}}"#.utf8)
        XCTAssertThrowsError(try routes.decode(empty))
        let success = Data(#"{"_tag":"Exit","requestId":3,"exit":{"_tag":"Success","value":{"sequence":88}}}"#.utf8)
        guard case .receipt(let id, .success(88)) = try routes.decode(success) else { return XCTFail("回包路由错误") }
        XCTAssertEqual(id, send.commandId)
        routes.retire(id)
        guard case .retired = try routes.decode(success) else { return XCTFail("重复回包") }
        XCTAssertEqual(routes[.shell], "1")
        XCTAssertEqual(routes[.thread], "2")
    }

    func testOnlyLocalUserIdentityCountsAcrossCacheEventsAndHistory() throws {
        let snapshot = try JSONDecoder().decode(ThreadBoundedSnapshot.self, from: Data(#"""
        {"snapshotSequence":4,"historyCursor":"older","hasMoreHistory":true,"latestLocalTurnOrdinal":4,
         "projection":{"thread":{"id":"t1","projectId":"p1","title":"Fixture"},
          "messages":[{"id":"wrong-thread","threadId":"other","role":"user","text":"fixture","streaming":false},
                      {"id":"assistant","threadId":"t1","role":"assistant","text":"fixture","streaming":false}],
          "visibleTurnItems":[{"sourceItemId":"i4","sourceThreadId":"other","position":0,"visibility":"inherited",
           "item":{"id":"i4","threadId":"other","type":"user_message","messageId":"inherited","text":"fixture"}}]}}
        """#.utf8))
        let cached = try JSONDecoder().decode(ThreadMessage.self, from: Data(#"""
        {"id":"cached","threadId":"t1","role":"user","text":"fixture","streaming":false}
        """#.utf8))
        let restored = TimelineSlice(rows: [ReadingItem(cached)] + snapshot.projection.readingItems,
                                     cursor: "restored", hasMore: true, verified: true, sequence: 4)
        var timeline = ThreadTimeline(snapshot: snapshot, restoring: restored)
        XCTAssertEqual(timeline.rows.count, 2)
        XCTAssertTrue(timeline.confirmedUserMessageIDs.isEmpty)
        let event = try JSONDecoder().decode(ThreadChange.self, from: Data(#"""
        {"kind":"event","sequence":8,"event":{"type":"message.updated","threadId":"t1",
         "payload":{"id":"new","threadId":"t1","role":"user","text":"fixture","streaming":false}}}
        """#.utf8))
        try timeline.apply(event)
        try timeline.apply(event)
        XCTAssertEqual(timeline.confirmedUserMessageIDs, [MessageID("new")!])
        let request = try XCTUnwrap(timeline.nextPage)
        let page = try JSONDecoder().decode(ThreadHistoryPage.self, from: Data(DeliveryHost.history.utf8))
        try timeline.prepend(page, for: request)
        XCTAssertEqual(timeline.confirmedUserMessageIDs, [MessageID("new")!, MessageID("older-user")!])
        XCTAssertEqual(timeline.sequence, 8)
    }

    func testExplicitHistoryCheckAndRejectionOfStaleRunAndRevokedSession() async throws {
        let host = DeliveryHost()
        await host.base.set(.device)
        let vault = TestVault()
        let service = T3Service(transport: host, proofs: TestProofs(), now: { Date(timeIntervalSince1970: 100) })
        let link = try PairingLink("https://desktop.example/office/pair#token=" + UUID().uuidString)
        let authorization = try await service.authorize(service.inspect(link), access: .interactive)
        try authorization.persist(in: vault)
        let session = EnvironmentSession(profile: authorization.profile, vault: vault, service: service)
        let shell = try await session.shell().snapshot
        let listing = try XCTUnwrap(shell.threads.first)
        let initial = ThreadTimeline(snapshot: try await session.thread(listing).snapshot)
        let scope = DeliveryScope(profile: session.profile, threadId: listing.id)
        let workspace = LiveWorkspace(session: session, shell: shell, timeline: initial) { _ in SubscriptionOnlySocket() }
        let ready = expectation(description: "两个订阅已同步")
        let listener = Task {
            try await workspace.run { update in
                if update.phase == .synchronized { ready.fulfill() }
            }
        }
        defer { listener.cancel() }
        await fulfillment(of: [ready], timeout: 3)
        let found = try await workspace.verify(MessageID("older-user")!, scope: scope, windowID: initial.windowID)
        XCTAssertTrue(found)
        let run = try XCTUnwrap(initial.controls(in: shell).activeRunId)
        XCTAssertEqual(run.rawValue, "original")
        XCTAssertEqual(initial.runUserMessageId?.rawValue, "run-user")
        await host.replaceRun()
        do {
            try await workspace.interrupt(runId: run, scope: scope, windowID: initial.windowID)
            XCTFail("桌面已经切换运行")
        } catch T3Error.runChanged {}
        let message = MessageDispatch(commandId: CommandID("c1")!, threadId: listing.id, messageId: MessageID("m1")!, text: "fixture")
        do {
            _ = try await workspace.dispatch(message, scope: scope, windowID: UUID())
            XCTFail("旧窗口不能写入")
        } catch T3Error.threadMismatch {}
        await host.base.set(.denied)
        do {
            _ = try await workspace.dispatch(message, scope: scope, windowID: initial.windowID)
            XCTFail("读权限已撤销")
        } catch T3Error.readDenied {}
        do { try await listener.value; XCTFail("失权应终止订阅") }
        catch T3Error.readDenied {}
    }
}

private actor DeliveryHost: HTTPTransport {
    let base = TestHost()
    private var run = "original"
    static let history = #"""
    {"snapshotSequence":99,"hasMoreHistory":false,"nextCursor":null,"items":[
     {"position":1,"visibility":"local","sourceItemId":"item","sourceThreadId":"t1",
      "item":{"id":"item","threadId":"t1","type":"user_message","messageId":"older-user","text":"fixture"}}]}
    """#

    func replaceRun() { run = "replacement" }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = try XCTUnwrap(request.url)
        if !url.path.contains("/orchestration/threads/") { return try await base.send(request) }
        let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
        if url.path.hasSuffix("/history") {
            XCTAssertTrue(url.query?.contains("cursor=older") == true)
            return (Data(Self.history.utf8), response)
        }
        let snapshot = #"""
        {"snapshotSequence":4,"historyCursor":"older","hasMoreHistory":true,"latestLocalTurnOrdinal":4,
         "projection":{"thread":{"id":"t1","projectId":"p1","title":"Fixture"},"messages":[],"visibleTurnItems":[],
          "runs":[{"id":"\#(run)","threadId":"t1","userMessageId":"run-user","ordinal":1,"status":"running"},
                  {"id":"queued","threadId":"t1","userMessageId":"queued-user","ordinal":2,"status":"queued"}]}}
        """#
        return (Data(snapshot.utf8), response)
    }
}

private struct SubscriptionOnlySocket: RPCSocket {
    private let incoming = AsyncStream<Data>.makeStream()

    func send(_ data: Data) async throws {
        let frame = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        guard frame["_tag"] as? String == "Request" else { return }
        XCTAssertNotEqual(frame["tag"] as? String, MessageDispatch.method, "旧操作或失权操作进入了网络")
        let id = try XCTUnwrap(frame["id"] as? String)
        let reply: [String: Any] = ["_tag": "Chunk", "requestId": id, "values": [["kind": "synchronized"]]]
        incoming.continuation.yield(try JSONSerialization.data(withJSONObject: reply))
    }

    func receive() async throws -> Data {
        var iterator = incoming.stream.makeAsyncIterator()
        guard let data = await iterator.next() else { throw T3Error.network }
        return data
    }

    func close() { incoming.continuation.finish() }
}
