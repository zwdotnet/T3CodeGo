import Foundation
import XCTest
@testable import T3ClientCore

final class ChatPresentationTests: XCTestCase {
    func testConversationMirrorsHistoryAndRunTimes() throws {
        let source = #"""
        {"snapshotSequence":4,"hasMoreHistory":true,"historyCursor":"page","latestLocalTurnOrdinal":2,
         "projection":{"thread":{"id":"t","projectId":"p","title":"示例"},
         "runs":[{"id":"r","threadId":"t","ordinal":1,"userMessageId":"u","status":"running","workStartedAt":"2026-08-01T01:02:03Z"}],
         "messages":[{"id":"u","threadId":"t","role":"user","text":"输入","streaming":false,
           "attachments":[{"type":"image","id":"a","name":"a.png"}]}],
         "visibleTurnItems":[{"position":0,"visibility":"local","sourceThreadId":"t","sourceItemId":"ui",
           "item":{"id":"ui","threadId":"t","type":"user_message","messageId":"u","text":"","textOmitted":true,"ordinal":2}}]}}
        """#
        var timeline = ThreadTimeline(snapshot: try JSONDecoder().decode(ThreadBoundedSnapshot.self, from: Data(source.utf8)))
        XCTAssertEqual(timeline.runStartedAt, "2026-08-01T01:02:03Z")
        XCTAssertEqual(timeline.activeRunId, RunID("r"))
        XCTAssertEqual(timeline.rows.first?.text, "输入")
        XCTAssertEqual(timeline.rows.first?.attachments?.first?.isImage, true)
        let message = #"""
        {"id":"m","threadId":"t","runId":"r","role":"assistant","text":"输出","streaming":false,
         "updatedAt":"2026-08-01T01:02:08Z","attachments":[{"id":"b","mimeType":"image/png","name":"b"}]}
        """#
        let mirror = #"""
        {"id":"ai","threadId":"t","runId":"r","type":"assistant_message","ordinal":3,"messageId":"m",
         "text":"","textOmitted":true,"completedAt":"2026-08-01T01:02:09Z"}
        """#
        let thread = timeline.threadId
        let decoder = JSONDecoder()
        try timeline.apply(.event(5, thread, .message(try decoder.decode(ThreadMessage.self, from: Data(message.utf8)))))
        let item = try decoder.decode(TurnItem.self, from: Data(mirror.utf8))
        try timeline.apply(.event(6, thread, .item(item)))
        try timeline.apply(.event(7, thread, .item(item)))
        XCTAssertEqual(timeline.rows.count, 2)
        XCTAssertEqual(timeline.rows.last?.text, "输出")
        XCTAssertEqual(timeline.rows.last?.attachments?.first?.id, "b")
        XCTAssertEqual(timeline.rows.last?.completedAt, "2026-08-01T01:02:09Z")
        let done = #"{"id":"r","threadId":"t","ordinal":1,"status":"completed"}"#
        try timeline.apply(.event(8, thread, .run(try decoder.decode(ThreadRun.self, from: Data(done.utf8)))))
        XCTAssertNil(timeline.activeRunId)
        let history = #"""
        {"snapshotSequence":1,"hasMoreHistory":false,"messages":[{"id":"old","threadId":"t","role":"assistant","text":"旧图",
          "streaming":false,"createdAt":"2026-08-01T00:00:00Z","attachments":[{"id":"old-image","name":"a.jpg"}]}],
         "items":[{"position":0,"visibility":"local","sourceThreadId":"t","sourceItemId":"old",
          "item":{"id":"old","threadId":"t","type":"assistant_message","messageId":"old","text":"旧图","ordinal":1}}]}
        """#
        let request = try XCTUnwrap(timeline.nextPage)
        try timeline.prepend(decoder.decode(ThreadHistoryPage.self, from: Data(history.utf8)), for: request)
        XCTAssertEqual(timeline.rows.first?.attachments?.first?.isImage, true)
        XCTAssertEqual(timeline.rows.first?.startedAt, "2026-08-01T00:00:00Z")
        XCTAssertEqual(timeline.sequence, 8)
    }

    func testImagePathsAndToolOutputReferences() throws {
        XCTAssertEqual(try ChatImageSource("/D:/demo%20files/图 (2).png"), .file("D:/demo files/图 (2).png"))
        XCTAssertEqual(try ChatImageSource(#"@image:"D:\demo\photo.png""#), .file("D:/demo/photo.png"))
        XCTAssertEqual(try ChatImageSource("MEDIA:./图.png"), .file("./图.png"))
        XCTAssertEqual(try ChatImageSource("attachment:demo-1"), .attachment("demo-1"))
        XCTAssertThrowsError(try ChatImageSource("file:////share/photo.png"))
        XCTAssertThrowsError(try ChatImageSource("ftp://desktop.example/photo.png"))
        let json = #"""
        {"position":1,"visibility":"local","sourceThreadId":"t","sourceItemId":"tool",
         "item":{"id":"tool","threadId":"t","type":"dynamic_tool","toolName":"render","output":{"content":[
            {"type":"text","text":"skip"},{"type":"image","mimeType":"image/png","data":"ZGVtbw=="},
            {"type":"image","source":{"type":"base64","media_type":"image/jpeg","data":"ZGVtbw=="}}]}}}
        """#
        let item = ReadingItem(try JSONDecoder().decode(ProjectedTurnItem.self, from: Data(json.utf8)))
        XCTAssertEqual(item.outputImageCount, 2)
        let id = try XCTUnwrap(item.outputImageItem)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(item), as: UTF8.self).contains("ZGVtbw=="))
        let request = ReadToolImage(resource: .init(threadId: try XCTUnwrap(ThreadID("t")), itemId: id, index: 1))
        let data = try JSONEncoder().encode(request)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: [String: Any]])
        XCTAssertEqual(fields["resource"]?["_tag"] as? String, "tool-output-image")
        XCTAssertEqual(fields["resource"]?["itemId"] as? String, "tool")
    }

    func testEffectiveReasoningChoice() throws {
        let sample = #"""
        {"id":"effort","label":"推理","type":"select","currentValue":"medium",
         "options":[{"id":"low","label":"低","isDefault":true},{"id":"medium","label":"中"}]}
        """#
        let selection = ThreadListing.Model(instanceId: "local", model: "code")
        let descriptor = try JSONDecoder().decode(ModelCatalog.Descriptor.self, from: Data(sample.utf8))
        XCTAssertEqual(descriptor.selectedChoice(for: selection)?.id, "medium")
        XCTAssertEqual(descriptor.selectedChoice(for: selection.setting(descriptor, to: "low"))?.id, "low")
        let changed = sample.replacingOccurrences(of: #""currentValue":"medium""#, with: #""currentValue":"unavailable""#)
        let fallback = try JSONDecoder().decode(ModelCatalog.Descriptor.self, from: Data(changed.utf8))
        XCTAssertEqual(fallback.selectedChoice(for: selection)?.id, "low")
    }

    func testSwitchKeepsSocketAndRetiresOldThread() async throws {
        let host = TestHost()
        let vault = TestVault()
        let service = T3Service(transport: host, proofs: TestProofs(), now: { Date(timeIntervalSince1970: 100) })
        let link = try PairingLink("https://desktop.example/office/pair#token=" + UUID().uuidString)
        let authorization = try await service.authorize(service.inspect(link), access: .readOnly)
        try authorization.persist(in: vault)
        let session = EnvironmentSession(profile: authorization.profile, vault: vault, service: service)
        let shell = try await session.shell().snapshot
        let first = try XCTUnwrap(shell.threads.first)
        let second = try XCTUnwrap(shell.archivedThreads.first)
        let socket = SwitchSocket()
        let workspace = LiveWorkspace(session: session, shell: shell, timeline: nil) { _ in socket }
        let ready = expectation(description: "shell 同步")
        let ids = [UUID(), UUID(), UUID()]
        let targets = [first, second, first]
        let opened = ids.map { expectation(description: $0.uuidString) }
        let listener = Task {
            try await workspace.run { update in
                guard update.phase == .synchronized else { return }
                guard let id = update.selectionID else { ready.fulfill(); return }
                guard let index = ids.firstIndex(of: id) else { XCTFail("未知选择"); return }
                XCTAssertEqual(update.timeline?.threadId, targets[index].id)
                XCTAssertEqual(update.timeline?.sequence, 8)
                opened[index].fulfill()
            }
        }
        defer { listener.cancel() }
        await fulfillment(of: [ready], timeout: 4)
        for index in ids.indices {
            try await workspace.openThread(targets[index], selectionID: ids[index], restoring: nil)
            await fulfillment(of: [opened[index]], timeout: 4)
        }
        let counts = await host.counts
        XCTAssertEqual(counts.shells, 1)
        let subscriptions = await socket.shellCount
        XCTAssertEqual(subscriptions, 1)
    }
}

actor SwitchSocket: RPCSocket {
    private let incoming = AsyncStream<Data>.makeStream()
    private(set) var shellCount = 0
    private var previous: String?

    func send(_ data: Data) async throws {
        let frame = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        if frame["_tag"] as? String == "Interrupt" {
            previous = frame["requestId"] as? String
            return
        }
        guard frame["_tag"] as? String == "Request" else { return }
        let id = try XCTUnwrap(frame["id"] as? String)
        var values: [[String: Any]] = []
        if frame["tag"] as? String == SubscribeShell.method {
            shellCount += 1
        } else {
            let payload = try XCTUnwrap(frame["payload"] as? [String: Any])
            XCTAssertNil(payload["afterSequence"])
            XCTAssertEqual(payload["acceptBoundedSnapshot"] as? Bool, true)
            let thread = try XCTUnwrap(payload["threadId"] as? String)
            if let previous {
                // 已注销流上的无效帧甚至不能触发解码或重新连接。
                try deliver(previous, [["kind": "stale"]])
            }
            let info = ["id": thread, "projectId": thread == "t1" ? "p1" : "p2", "title": "示例"]
            let projection: [String: Any] = ["thread": info, "messages": [], "visibleTurnItems": []]
            values.append(["kind": "snapshot", "snapshotSequence": 6, "projection": projection])
            let message: [String: Any] = ["id": "progress", "threadId": thread, "role": "assistant",
                                          "text": "正在核对", "streaming": true]
            values.append(["kind": "event", "sequence": 7,
                           "event": ["type": "message.updated", "threadId": thread, "payload": message]])
            values.append(["kind": "unknown-event", "eventType": "sample", "sequence": 8])
        }
        values.append(["kind": "synchronized"])
        try deliver(id, values)
    }

    private func deliver(_ id: String, _ values: [[String: Any]]) throws {
        let chunk: [String: Any] = ["_tag": "Chunk", "requestId": id, "values": values]
        incoming.continuation.yield(try JSONSerialization.data(withJSONObject: chunk))
    }

    func receive() async throws -> Data {
        var iterator = incoming.stream.makeAsyncIterator()
        guard let data = await iterator.next() else { throw T3Error.network }
        return data
    }

    nonisolated func close() { incoming.continuation.finish() }
}
