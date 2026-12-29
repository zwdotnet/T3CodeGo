import Foundation
import T3ClientCore
import XCTest

final class OrchestrationV2Tests: XCTestCase {
    private typealias Object = [String: Any]
    private let decoder = JSONDecoder()
    private let encoder = JSONEncoder()

    private func fixture(_ name: String) throws -> Data {
        #if SWIFT_PACKAGE
        let bundle = Bundle.module
        #else
        let bundle = Bundle(for: OrchestrationV2Tests.self)
        #endif
        let url = try XCTUnwrap(bundle.url(forResource: name, withExtension: "json"))
        return try Data(contentsOf: url)
    }

    private func object(_ data: Data) throws -> Object {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? Object)
    }

    private func assertMissing<T: Decodable>(_ type: T.Type, in value: Object, path: String,
                                              file: StaticString = #filePath, line: UInt = #line) throws {
        let data = try JSONSerialization.data(withJSONObject: value)
        XCTAssertThrowsError(try decoder.decode(type, from: data), file: file, line: line) { error in
            guard case DecodingError.keyNotFound(let key, let context) = error else {
                return XCTFail("缺字段应明确报告 keyNotFound，实际为 \(error)", file: file, line: line)
            }
            let keys = context.codingPath.map { $0.intValue.map(String.init) ?? $0.stringValue }
            XCTAssertEqual((keys + [key.stringValue]).joined(separator: "."), path, file: file, line: line)
        }
    }

    func testBoundedSnapshotDecodesOrderedProjection() throws {
        let data = try fixture("v2-thread-bounded-snapshot")
        let snapshot = try decoder.decode(ThreadBoundedSnapshot.self, from: data)
        XCTAssertEqual(snapshot.snapshotSequence, 100)
        XCTAssertEqual(snapshot.historyCursor, "fixture-v2-before-10")
        XCTAssertTrue(snapshot.hasMoreHistory)
        XCTAssertEqual(snapshot.latestLocalTurnOrdinal, 17)
        let projection = snapshot.projection
        XCTAssertEqual(projection.thread.id.rawValue, "thread-v2")
        XCTAssertEqual(projection.thread.projectId.rawValue, "project-v2")
        XCTAssertEqual(projection.thread.title, "Verify native V2 support")
        XCTAssertEqual(projection.messages.map(\.role), [.user, .assistant, .user])
        let rows = projection.visibleTurnItems
        XCTAssertEqual(rows.map(\.position), Array(UInt64(0)..<8))
        XCTAssertEqual(rows.map(\.item.type), [
            "user_message", "reasoning", "command_execution", "assistant_message",
            "approval_request", "user_input_request", "todo_list", "user_message"
        ])
        XCTAssertEqual(rows.compactMap(\.item.messageId), projection.messages.map(\.id))
        let messages = rows.filter { $0.item.messageId != nil }
        XCTAssertEqual(messages.compactMap(\.item.text), projection.messages.map(\.text))
        let timeline = ThreadTimeline(snapshot: snapshot)
        XCTAssertEqual(timeline.rows.map(\.kind), [.user, .activity, .activity, .assistant,
                                                  .activity, .activity, .activity, .user])
        XCTAssertEqual(timeline.runStatus, "waiting")
        XCTAssertEqual(timeline.pendingRequestCount, 2)
        XCTAssertEqual(timeline.rows.first { $0.activityType == "user_input_request" }?.text,
                       "Which clients should be checked?")
        XCTAssertEqual(timeline.rows.first { $0.activityType == "todo_list" }?.text,
                       "Read contracts\nVerify Swift fixtures")
    }

    func testEncodeTextSubmissionAndDispatchEnvelope() throws {
        let command = MessageDispatch(commandId: try XCTUnwrap(CommandID("example-command")),
                                      threadId: try XCTUnwrap(ThreadID("example-thread")),
                                      messageId: try XCTUnwrap(MessageID("example-message")),
                                      text: "请概括当前修改。")
        let expected = try object(fixture("dispatch-text"))
        let actual = try object(encoder.encode(command))
        XCTAssertEqual(actual as NSDictionary, expected as NSDictionary)
        let frame = try object(encoder.encode(RPCRequest(id: 8, payload: command)))
        XCTAssertEqual(frame["_tag"] as? String, "Request")
        XCTAssertEqual(frame["id"] as? String, "8")
        XCTAssertEqual(frame["tag"] as? String, "orchestration.dispatchCommand")
        XCTAssertEqual(frame["payload"] as? NSDictionary, expected as NSDictionary)
        XCTAssertEqual(frame["headers"] as? [[String]], [])
    }

    func testExperimentalSendCommandRetainsAttachmentsAndModel() throws {
        let data = try fixture("v2-send-command")
        let command = try decoder.decode(MessageDispatch.self, from: data)
        XCTAssertEqual(command.commandId.rawValue, "command-v2-send")
        XCTAssertEqual(command.attachments.map(\.type), [.image, .file])
        XCTAssertEqual(command.attachments.last?.source?._tag, .pastedText)
        XCTAssertEqual(command.modelSelection?.instanceId, "codex")
        XCTAssertEqual(try object(encoder.encode(command)) as NSDictionary, try object(data) as NSDictionary)
    }

    func testSubscriptionMatchesV2ExampleAndRequiresThreadID() throws {
        XCTAssertEqual(OrchestrationV2.versionHeader, "x-t3-orchestration-protocol")
        XCTAssertEqual(OrchestrationV2.version, 2)
        let payload = SubscribeThread(threadId: try XCTUnwrap(ThreadID("example-thread")), afterSequence: 42)
        let request = RPCRequest(id: 7, payload: payload)
        let expected = try object(fixture("subscribe-thread"))
        XCTAssertEqual(try object(encoder.encode(request)) as NSDictionary, expected as NSDictionary)
        var invalid = try XCTUnwrap(expected["payload"] as? Object)
        invalid.removeValue(forKey: "threadId")
        try assertMissing(SubscribeThread.self, in: invalid, path: "threadId")
    }

    func testDispatchRejectsEveryMissingRequiredField() throws {
        let command = try object(fixture("dispatch-text"))
        for key in ["type", "createdBy", "creationSource", "commandId", "threadId", "messageId", "text", "attachments", "dispatchMode"] {
            var invalid = command
            invalid.removeValue(forKey: key)
            try assertMissing(MessageDispatch.self, in: invalid, path: key)
        }
    }

    func testIDsAndWireDiscriminatorsCannotSilentlyChange() throws {
        let command = try object(fixture("dispatch-text"))
        for (key, replacement) in [("threadId", ""), ("commandId", " leading"), ("messageId", " \n"),
                                   ("type", "run.interrupt"), ("createdBy", "invalid"), ("creationSource", "invalid")] {
            var invalid = command
            invalid[key] = replacement
            let data = try JSONSerialization.data(withJSONObject: invalid)
            XCTAssertThrowsError(try decoder.decode(MessageDispatch.self, from: data)) { error in
                guard case DecodingError.dataCorrupted(let context) = error else {
                    return XCTFail("预期字段内容错误，实际为 \(error)")
                }
                XCTAssertEqual(context.codingPath.last?.stringValue, key)
            }
        }
    }

    func testSnapshotMissingIDsReportNestedPaths() throws {
        var snapshot = try object(fixture("v2-thread-bounded-snapshot"))
        let valid = try XCTUnwrap(snapshot["projection"] as? Object)
        var projection = valid
        var thread = try XCTUnwrap(valid["thread"] as? Object)
        thread.removeValue(forKey: "id")
        projection["thread"] = thread
        snapshot["projection"] = projection
        try assertMissing(ThreadBoundedSnapshot.self, in: snapshot, path: "projection.thread.id")

        projection = valid
        var rows = try XCTUnwrap(valid["visibleTurnItems"] as? [Object])
        var first = try XCTUnwrap(rows.first?["item"] as? Object)
        first.removeValue(forKey: "messageId")
        rows[0]["item"] = first
        projection["visibleTurnItems"] = rows
        snapshot["projection"] = projection
        try assertMissing(ThreadBoundedSnapshot.self, in: snapshot, path: "projection.visibleTurnItems.0.item.messageId")
    }

    func testProjectionGuardsLocalThreadAndItemIdentityButAllowsInheritance() throws {
        let snapshot = try object(fixture("v2-thread-bounded-snapshot"))
        var projection = try XCTUnwrap(snapshot["projection"] as? Object)
        let rows = try XCTUnwrap(projection["visibleTurnItems"] as? [Object])
        var row = try XCTUnwrap(rows.first)
        func read(_ visible: [Object]) throws -> ThreadProjection {
            projection["visibleTurnItems"] = visible
            let data = try JSONSerialization.data(withJSONObject: projection)
            return try decoder.decode(ThreadProjection.self, from: data)
        }
        XCTAssertThrowsError(try read([row, row]))
        row["sourceThreadId"] = "parent-thread"
        XCTAssertThrowsError(try read([row]))
        var item = try XCTUnwrap(row["item"] as? Object)
        item["threadId"] = "parent-thread"
        row["item"] = item
        row["visibility"] = "inherited"
        XCTAssertEqual(try read([row]).visibleTurnItems.first?.visibility, .inherited)
        row["sourceItemId"] = "mismatched-item"
        XCTAssertThrowsError(try read([row]))
    }

    func testBoundedSnapshotDistinguishesNullFromMissingAndRejectsBadCursors() throws {
        var snapshot = try object(fixture("v2-thread-bounded-snapshot"))
        for key in ["historyCursor", "latestLocalTurnOrdinal", "snapshotSequence", "hasMoreHistory"] {
            var invalid = snapshot
            invalid.removeValue(forKey: key)
            try assertMissing(ThreadBoundedSnapshot.self, in: invalid, path: key)
        }
        for cursor in [NSNull(), "", " bad "] as [Any] {
            snapshot["historyCursor"] = cursor
            let data = try JSONSerialization.data(withJSONObject: snapshot)
            XCTAssertThrowsError(try decoder.decode(ThreadBoundedSnapshot.self, from: data))
        }
        snapshot["historyCursor"] = NSNull()
        snapshot["hasMoreHistory"] = false
        snapshot["latestLocalTurnOrdinal"] = NSNull()
        let data = try JSONSerialization.data(withJSONObject: snapshot)
        XCTAssertNil(try decoder.decode(ThreadBoundedSnapshot.self, from: data).historyCursor)
        snapshot["snapshotSequence"] = -1
        let invalid = try JSONSerialization.data(withJSONObject: snapshot)
        XCTAssertThrowsError(try decoder.decode(ThreadBoundedSnapshot.self, from: invalid))
    }
}
