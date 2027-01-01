import Foundation
import XCTest
@testable import T3ClientCore

final class ConversationActivityTests: XCTestCase {
    func testToolImagesAndRunOutcomeAreIndependentOfCommandExitCodes() throws {
        let json = #"""
        {"snapshotSequence":1,"historyCursor":null,"hasMoreHistory":false,"latestLocalTurnOrdinal":2,
         "projection":{"thread":{"id":"t","projectId":"p","title":"Test"},"messages":[],
          "runs":[{"id":"r","threadId":"t","ordinal":1,"status":"running"}],
          "visibleTurnItems":[
            {"position":0,"visibility":"local","sourceThreadId":"t","sourceItemId":"a",
             "item":{"threadId":"t","runId":"r","type":"command_execution","id":"a","status":"failed","exitCode":1}},
            {"position":1,"visibility":"local","sourceThreadId":"t","sourceItemId":"b",
             "item":{"threadId":"t","runId":"r","type":"dynamic_tool","id":"b","toolName":"Read",
                     "viewedImagePath":"/C:/Temp/preview #2.png","status":"completed"}}]}}
        """#
        let decoder = JSONDecoder()
        var timeline = ThreadTimeline(snapshot: try decoder.decode(ThreadBoundedSnapshot.self, from: Data(json.utf8)))
        let path = try XCTUnwrap(timeline.rows.last?.viewedImagePath)
        XCTAssertEqual(path, "C:/Temp/preview #2.png")
        for raw in [path, "/C:/Temp/preview #2.png", #"C:\Temp\preview #2.png"#] {
            let request = try ReadThreadFile(threadId: timeline.threadId, path: raw, download: false)
            XCTAssertEqual(request.resource.path, path)
            XCTAssertNil(request.resource.hostOnly)
        }
        XCTAssertThrowsError(try ReadThreadFile(threadId: timeline.threadId, path: #"\\host\share\a.jpg"#, download: false))
        XCTAssertEqual(timeline.rows.first?.status, "failed")
        XCTAssertTrue(timeline.rows.allSatisfy { $0.runIssue == nil })
        let failure = #"""
        {"kind":"event","sequence":2,"event":{"threadId":"t","type":"run.updated",
         "payload":{"threadId":"t","id":"r","ordinal":1,"status":"failed"}}}
        """#
        try timeline.apply(decoder.decode(ThreadChange.self, from: Data(failure.utf8)))
        XCTAssertEqual(timeline.rows.last?.runIssue, .failed)
    }

    func testSendNowTargetsOnlyTheObservedQueueAndActiveRun() throws {
        let json = #"""
        {"snapshotSequence":4,"historyCursor":null,"hasMoreHistory":false,"latestLocalTurnOrdinal":2,
         "projection":{"thread":{"id":"t","projectId":"p","title":"Test"},"visibleTurnItems":[],
          "runs":[{"id":"r","threadId":"t","ordinal":1,"status":"running"},
                  {"id":"q","threadId":"t","ordinal":2,"status":"queued","userMessageId":"m","queuePosition":1}],
          "messages":[{"id":"m","threadId":"t","role":"user","text":"Q","runId":"q","streaming":false,
                       "attachments":[{"type":"image","id":"pic","name":"a.png"}]}]}}
        """#
        let decoder = JSONDecoder()
        var timeline = ThreadTimeline(snapshot: try decoder.decode(ThreadBoundedSnapshot.self, from: Data(json.utf8)))
        func payload(_ command: InteractionCommand) throws -> [String: String] {
            try decoder.decode([String: String].self, from: JSONEncoder().encode(command))
        }
        func update(_ fields: String) throws {
            let event = #"{"kind":"event","sequence":\#(timeline.sequence+1),"event":{"type":"run.updated","threadId":"t","payload":{"threadId":"t",\#(fields)}}}"#
            try timeline.apply(decoder.decode(ThreadChange.self, from: Data(event.utf8)))
        }
        let steer = try XCTUnwrap(timeline.queuedMessages.first?.sendNow())
        XCTAssertTrue(steer.matches(timeline))
        XCTAssertEqual(try payload(steer), ["type": "queued-message.promote-to-steer", "threadId": "t",
                                            "queuedRunId": "q", "targetRunId": "r", "commandId": steer.commandId.rawValue])
        try update(#""id":"r","ordinal":1,"status":"completed""#)
        XCTAssertFalse(steer.matches(timeline))
        let start = try XCTUnwrap(timeline.queuedMessages.first?.sendNow())
        XCTAssertEqual(try payload(start), ["type": "queued-run.start", "threadId": "t", "runId": "q",
                                            "commandId": start.commandId.rawValue])
        try update(#""id":"next","ordinal":3,"status":"running""#)
        XCTAssertFalse(start.matches(timeline))
        XCTAssertFalse(steer.matches(timeline))
        try update(#""id":"q","ordinal":2,"status":"queued","userMessageId":"m","steerWhenReadyRunId":"next""#)
        XCTAssertNil(timeline.queuedMessages.first?.sendNow())
        XCTAssertEqual(timeline.queuedMessages.first?.attachments.first?.id, "pic")
    }

    func testOnlyFinalReplyGetsActionsAfterRunCompletion() throws {
        let json = #"""
        {"snapshotSequence":4,"historyCursor":null,"hasMoreHistory":false,"latestLocalTurnOrdinal":4,
         "projection":{"thread":{"id":"t","projectId":"p","title":"Test"},"messages":[],
          "runs":[{"id":"r","threadId":"t","ordinal":1,"status":"running"}],
          "visibleTurnItems":[
            {"position":0,"visibility":"local","sourceThreadId":"t","sourceItemId":"a",
             "item":{"threadId":"t","runId":"r","type":"assistant_message","id":"a","messageId":"a","text":"A","phase":"commentary"}},
            {"position":1,"visibility":"local","sourceThreadId":"t","sourceItemId":"b",
             "item":{"threadId":"t","runId":"r","type":"assistant_message","id":"b","messageId":"b","text":"B","phase":"partial_answer"}},
            {"position":2,"visibility":"local","sourceThreadId":"t","sourceItemId":"c",
             "item":{"threadId":"t","runId":"r","type":"assistant_message","id":"c","messageId":"c","text":"C","phase":"final_answer"}},
            {"position":3,"visibility":"local","sourceThreadId":"t","sourceItemId":"d",
             "item":{"threadId":"t","runId":"r","type":"assistant_message","id":"d","messageId":"d","text":"D","delivery":"async"}}]}}
        """#
        let decoder = JSONDecoder()
        var timeline = ThreadTimeline(snapshot: try decoder.decode(ThreadBoundedSnapshot.self, from: Data(json.utf8)))
        XCTAssertTrue(timeline.finalReplyIDs.isEmpty)
        let done = #"""
        {"kind":"event","sequence":5,"event":{"threadId":"t","type":"run.updated",
          "payload":{"threadId":"t","id":"r","ordinal":1,"status":"completed"}}}
        """#
        try timeline.apply(decoder.decode(ThreadChange.self, from: Data(done.utf8)))
        XCTAssertEqual(timeline.rows.map(\.text), ["A", "B", "C", "D"])
        XCTAssertEqual(timeline.finalReplyIDs, [timeline.rows[2].id])
        let cached = try decoder.decode([ReadingItem].self, from: JSONEncoder().encode(timeline.rows))
        XCTAssertTrue(ReadingItem.finalReplyIDs(in: Array(cached.prefix(2)), unfinishedRuns: [], running: false).isEmpty)
        XCTAssertEqual(ReadingItem.finalReplyIDs(in: cached, unfinishedRuns: [], running: false), timeline.finalReplyIDs)
    }

    func testLegacyTurnsStreamingAndInterleavedMessages() throws {
        let json = #"""
        [{"id":"a","threadId":"t","role":"assistant","text":"A","streaming":false},
         {"id":"b","threadId":"t","role":"assistant","text":"B","streaming":false},
         {"id":"u","threadId":"t","role":"user","text":"U","streaming":false},
         {"id":"c","threadId":"t","role":"assistant","runId":"r","text":"C","streaming":false},
         {"id":"queued","threadId":"t","role":"user","text":"Q","streaming":false},
         {"id":"d","threadId":"t","role":"assistant","runId":"r","text":"D","streaming":false},
         {"id":"u2","threadId":"t","role":"user","text":"U2","streaming":false},
         {"id":"e","threadId":"t","role":"assistant","text":"E","streaming":false},
         {"id":"f","threadId":"t","role":"assistant","text":"F","streaming":true}]
        """#
        var rows = try JSONDecoder().decode([ThreadMessage].self, from: Data(json.utf8)).map(ReadingItem.init)
        XCTAssertEqual(ReadingItem.finalReplyIDs(in: rows, unfinishedRuns: [], running: false), ["message-b", "message-d"])
        rows.removeLast()
        XCTAssertEqual(ReadingItem.finalReplyIDs(in: rows, unfinishedRuns: ["r"], running: true), ["message-b"])
        XCTAssertEqual(ReadingItem.finalReplyIDs(in: rows, unfinishedRuns: [], running: false), ["message-b", "message-d", "message-e"])
    }

    func testAttentionKeepsRunningThreadsAndClearsReadResults() throws {
        func thread(_ fields: String) throws -> ThreadListing {
            let raw = #"{"id":"t","projectId":"p","title":"Test","updatedAt":"2026-01-01T02:00:00Z",\#(fields)}"#
            return try JSONDecoder().decode(ThreadListing.self, from: Data(raw.utf8))
        }
        let active = try thread(#""status":"running","activeRunId":"one","activityRunStartedAt":"2026-01-01T01:00:00Z","lastVisitedAt":"2026-01-01T01:01:00Z""#)
        XCTAssertEqual(active.attention(after: nil), .running("one"))
        // 构建 11 会把运行中的会话写为已读，升级后应立即恢复显示。
        let seen = try JSONDecoder().decode(ThreadListing.Attention.self, from: Data(#"{"running":{"_0":"one"}}"#.utf8))
        XCTAssertEqual(active.attention(after: seen), .running("one"))
        let progress = try thread(#""status":"idle","activityRunStatus":"running","activeRunId":"one""#)
        XCTAssertEqual(progress.attention(after: seen), .running("one"))
        let done = try thread(#""status":"completed","latestRunId":"one""#)
        let result = try XCTUnwrap(done.attention(after: seen))
        let saved = try JSONDecoder().decode(ThreadListing.Attention.self, from: JSONEncoder().encode(result))
        XCTAssertNil(done.attention(after: saved))
        XCTAssertNotNil(try thread(#""status":"running","activeRunId":"two""#).attention(after: saved))
        XCTAssertNotNil(try thread(#""status":"completed","latestRunId":"two""#).attention(after: saved))
        let visited = try thread(#""status":"completed","latestRunCompletedAt":"2026-01-01T01:00:00Z","lastVisitedAt":"2026-01-01T01:01:00Z""#)
        XCTAssertNil(visited.attention(after: nil))
        XCTAssertNil(try thread(#""status":"completed","latestRunQuiet":true"#).attention(after: nil))
        XCTAssertNil(try thread(#""status":"running","lineage":{"relationshipToParent":"subagent"}"#).attention(after: nil))
        XCTAssertNil(try thread(#""status":"waiting""#).attention(after: nil))
    }

    func testProjectsFollowVisibleActivityAcrossShellUpdates() throws {
        let json = #"""
        {"snapshotSequence":3,"projects":[
          {"id":"empty","title":"A","workspaceRoot":"/empty"},
          {"id":"new","title":"B","workspaceRoot":"/new"},
          {"id":"old","title":"B","workspaceRoot":"/old"},
          {"id":"live","title":"C","workspaceRoot":"/live"}],
         "threads":[
          {"id":"child","projectId":"empty","title":"Child","status":"running","lineage":{"relationshipToParent":"subagent"},"updatedAt":"2026-03-08T09:00:00Z"},
          {"id":"a","projectId":"old","title":"A","status":"idle","updatedAt":"2026-03-03T08:00:00+08:00"},
          {"id":"b","projectId":"new","title":"B","status":"completed","updatedAt":"2026-03-03T00:00:00.500Z"},
          {"id":"c","projectId":"live","title":"C","status":"running","updatedAt":"2026-03-01T00:00:00Z"},
          {"id":"d","projectId":"new","title":"D","status":"idle","updatedAt":"2026-02-28T00:00:00Z"}],
         "archivedThreads":[{"id":"e","projectId":"empty","title":"E","status":"completed","updatedAt":"2026-03-09T00:00:00Z"}]}
        """#
        let decoder = JSONDecoder()
        var shell = try decoder.decode(ShellSnapshot.self, from: Data(json.utf8))
        func order() -> [String] {
            shell.projectsByActivity(in: shell.listedThreads(archived: false)).map(\.id.rawValue)
        }
        XCTAssertEqual(order(), ["live", "new", "old", "empty"])
        let started = #"""
        {"kind":"thread.updated","sequence":4,"location":"active","thread":{
          "id":"a","projectId":"old","title":"A","status":"idle","activityRunStatus":"starting","updatedAt":"2026-03-04T00:00:00Z"}}
        """#
        let finished = #"""
        {"kind":"thread.updated","sequence":5,"location":"active","thread":{
          "id":"a","projectId":"old","title":"A","status":"completed","updatedAt":"2026-03-05T00:00:00Z"}}
        """#
        try shell.apply(decoder.decode(ShellChange.self, from: Data(started.utf8)))
        XCTAssertEqual(order(), ["old", "live", "new", "empty"])
        try shell.apply(decoder.decode(ShellChange.self, from: Data(finished.utf8)))
        XCTAssertEqual(order(), ["live", "old", "new", "empty"])
        XCTAssertEqual(shell.projects.map(\.id.rawValue), ["empty", "new", "old", "live"])
    }
}
