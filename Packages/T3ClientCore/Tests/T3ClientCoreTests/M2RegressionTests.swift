import Foundation
import XCTest
@testable import T3ClientCore

struct HistoryFixture {
    typealias Object = [String: Any]

    func decode<T: Decodable>(_ value: Object) throws -> T {
        let data = try JSONSerialization.data(withJSONObject: value)
        return try JSONDecoder().decode(T.self, from: data)
    }

    func row(_ number: Int) -> Object {
        let item: Object = ["id": "i\(number)", "threadId": "t", "type": "assistant_message",
                            "messageId": "m\(number)", "ordinal": number, "text": "fixture-\(number)",
                            "runId": NSNull(), "streaming": false]
        return ["position": number, "visibility": "local", "sourceThreadId": "t",
                "sourceItemId": "i\(number)", "item": item]
    }

    func snapshot(_ range: ClosedRange<Int>, sequence: Int = 700) throws -> ThreadBoundedSnapshot {
        let projection: Object = ["thread": ["id": "t", "projectId": "p", "title": "Fixture"],
                                  "messages": [], "visibleTurnItems": range.map(row)]
        return try decode(["snapshotSequence": sequence, "projection": projection, "hasMoreHistory": true,
                           "historyCursor": "before-\(range.lowerBound)", "latestLocalTurnOrdinal": range.upperBound])
    }

    func prepend(_ range: ClosedRange<Int>, to timeline: inout ThreadTimeline) throws {
        let request = try XCTUnwrap(timeline.nextPage)
        let page: ThreadHistoryPage = try decode([
            "snapshotSequence": 999, "items": range.map(row), "hasMoreHistory": range.lowerBound > 1,
            "nextCursor": range.lowerBound > 1 ? "before-\(range.lowerBound)" as Any : NSNull()
        ])
        XCTAssertTrue(try timeline.prepend(page, for: request))
    }
}

final class M2RegressionTests: XCTestCase {
    private typealias Object = HistoryFixture.Object
    private let history = HistoryFixture()

    func testRepositoryIdentitySupplementDoesNotReplaceShellOrAdvanceReplay() throws {
        let project = ["id": "p", "title": "Fixture", "workspaceRoot": "/fixture"]
        let thread = ["id": "t", "projectId": "p", "title": "Thread", "status": "idle",
                      "updatedAt": "2026-12-29T00:00:00Z"]
        let original: ShellSnapshot = try history.decode(["snapshotSequence": 3, "projects": [project],
                                                  "threads": [thread], "archivedThreads": []])
        var shell = original
        let empty: Object = ["snapshotSequence": 8, "projects": [project], "threads": [], "archivedThreads": []]
        try shell.apply(history.decode(["kind": "snapshot", "resolvedRepositoryIdentityRoots": ["/fixture"], "snapshot": empty]))
        XCTAssertEqual(shell, original)
        try shell.apply(history.decode(["kind": "cursor", "sequence": 5]))
        XCTAssertEqual(shell.snapshotSequence, 5)
        try shell.apply(history.decode(["kind": "snapshot", "snapshot": empty]))
        XCTAssertTrue(shell.threads.isEmpty)
        XCTAssertEqual(shell.snapshotSequence, 8)
    }

    func testRefreshRestoresVerifiedSliceAndContinuesBeforeItsFirstRow() throws {
        let latest = try history.snapshot(211...220)
        var timeline = ThreadTimeline(snapshot: latest)
        for first in [171, 131, 91, 51, 11] {
            try history.prepend(first...(first + 39), to: &timeline)
        }
        let saved = timeline.slice(limit: 200)
        var restored = ThreadTimeline(snapshot: latest, restoring: saved)
        XCTAssertEqual(restored.rows.count, 170)
        XCTAssertEqual(restored.historyCursor, "before-51")
        XCTAssertTrue(restored.rows.contains { $0.id == "1:ti80" })
        try history.prepend(11...50, to: &restored)
        try history.prepend(1...10, to: &restored)
        XCTAssertEqual(restored.rows.compactMap { $0.messageId?.rawValue }, (1...220).map { "m\($0)" })
        XCTAssertEqual(restored.sequence, 700)
        let changed = ThreadTimeline(snapshot: try history.snapshot(211...220, sequence: 701), restoring: saved)
        XCTAssertEqual(changed.rows.count, 10)
    }

    func testHistoricalMirrorWaitsForItsPageAcrossIntermediateCursors() throws {
        var timeline = ThreadTimeline(snapshot: try history.snapshot(91...100))
        let message: Object = ["threadId": "t", "id": "m2", "runId": NSNull(), "role": "assistant",
                               "text": "live", "streaming": true]
        let mirror = try XCTUnwrap(history.row(2)["item"] as? Object)
        try timeline.apply(.event(710, timeline.threadId, .message(history.decode(message))))
        try timeline.apply(.event(711, timeline.threadId, .item(history.decode(mirror))))
        for range in [51...90, 11...50, 1...10] {
            XCTAssertEqual(timeline.historyCursor, "before-\(range.upperBound + 1)")
            XCTAssertFalse(timeline.rows.contains { $0.messageId?.rawValue == "m2" })
            try history.prepend(range, to: &timeline)
        }
        XCTAssertEqual(timeline.rows.map(\.id), (1...100).map { "1:ti\($0)" })
        XCTAssertEqual(timeline.rows[1].text, "live")
        XCTAssertEqual(timeline.sequence, 711)
        XCTAssertNil(timeline.historyCursor)
        let restored = ThreadTimeline(snapshot: try history.snapshot(91...100, sequence: 711), restoring: timeline.slice(limit: 200))
        XCTAssertEqual(restored.rows, timeline.rows)
    }

    func testDelayedPagePlacesRunlessMessageAtItsActualPositionAndKeepsLiveText() throws {
        var timeline = ThreadTimeline(snapshot: try history.snapshot(3...4))
        let request = try XCTUnwrap(timeline.nextPage)
        let message: Object = ["threadId": "t", "id": "m2", "runId": NSNull(), "role": "assistant",
                               "text": "live", "streaming": true]
        try timeline.apply(history.decode(["kind": "event", "sequence": 710,
                                   "event": ["type": "message.updated", "threadId": "t", "payload": message]]))
        let page: ThreadHistoryPage = try history.decode(["snapshotSequence": 700, "items": [1, 2, 2, 3].map(history.row),
                                                          "hasMoreHistory": false, "nextCursor": NSNull()])
        XCTAssertTrue(try timeline.prepend(page, for: request))
        XCTAssertEqual(timeline.rows.map(\.id), ["1:ti1", "1:ti2", "1:ti3", "1:ti4"])
        let second = try XCTUnwrap(timeline.rows.first { $0.messageId?.rawValue == "m2" })
        XCTAssertEqual(second.text, "live")
        XCTAssertTrue(second.streaming)
        XCTAssertEqual(timeline.sequence, 710)
    }
}
