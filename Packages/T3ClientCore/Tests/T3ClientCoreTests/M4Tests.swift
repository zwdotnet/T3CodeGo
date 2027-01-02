import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import T3ClientCore
import XCTest

final class M4Tests: XCTestCase {
    private typealias Object = [String: Any]

    private func payload(_ command: InteractionCommand?) throws -> Object {
        let data = try JSONEncoder().encode(XCTUnwrap(command))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? Object)
    }

    private func fixture() throws -> ThreadTimeline {
        #if SWIFT_PACKAGE
        let bundle = Bundle.module
        #else
        let bundle = Bundle(for: M4Tests.self)
        #endif
        let url = try XCTUnwrap(bundle.url(forResource: "v2-thread-bounded-snapshot", withExtension: "json"))
        let data = try Data(contentsOf: url)
        return ThreadTimeline(snapshot: try JSONDecoder().decode(ThreadBoundedSnapshot.self, from: data))
    }

    private func event(_ type: String, _ payload: Object, to timeline: inout ThreadTimeline) throws {
        let value: Object = ["kind": "event", "sequence": timeline.sequence + 1,
                             "event": ["type": type, "threadId": timeline.threadId.rawValue, "payload": payload]]
        let data = try JSONSerialization.data(withJSONObject: value)
        try timeline.apply(JSONDecoder().decode(ThreadChange.self, from: data))
    }

    func testOlderVerificationCannotResurrectCancelledQueueOrLowerWatermark() throws {
        var live = try fixture()
        let original = try XCTUnwrap(live.queuedMessages.first)
        let target = InteractionID.queue(original.id)
        let base = live.sequence
        var earlier = live
        try earlier.apply(.event(base + 10, live.threadId, .skipped))
        var later = earlier
        try later.apply(.event(base + 19, live.threadId, .skipped))
        let run: Object = ["id": original.id.rawValue, "threadId": "thread-v2", "ordinal": 3,
                           "userMessageId": "message-v2-queued", "status": "cancelled"]
        try event("run.updated", run, to: &later)
        live.reconcileInteractions(from: later, targets: [target])
        let revision = live.interactionRevision
        live.reconcileInteractions(from: earlier, targets: [target])
        XCTAssertEqual(live.sequence, base)
        XCTAssertEqual(live.interactionRevision, revision)
        XCTAssertFalse(live.acceptsVerification(earlier.sequence, for: target))
        try live.apply(.event(base + 10, live.threadId, .skipped))
        for _ in 11...20 {
            try event("run.updated", run.merging(["status": "queued"]) { _, new in new }, to: &live)
            XCTAssertTrue(live.queuedMessages.isEmpty)
            XCTAssertEqual(live.runStatus(original.id), "cancelled")
        }
        XCTAssertEqual(live.sequence, later.sequence)
    }

    func testQueuePositionOriginalIdentityAndAttachmentPreservation() throws {
        var timeline = try fixture()
        let queued = try XCTUnwrap(timeline.queuedMessages.first)
        XCTAssertEqual(queued.position, 1)
        XCTAssertTrue(queued.held)
        XCTAssertEqual(queued.attachments.map(\.name), ["requirements.txt"])
        XCTAssertNil(queued.edit(" \n"))
        let edit = try XCTUnwrap(queued.edit("revision"))
        let cancel = try XCTUnwrap(queued.cancel())
        XCTAssertNotEqual(edit.commandId, cancel.commandId)
        let wire = try payload(edit)
        XCTAssertEqual(wire["type"] as? String, "queued-run.edit")
        XCTAssertEqual(wire["runId"] as? String, queued.id.rawValue)
        XCTAssertEqual(Set(wire.keys), ["threadId", "runId", "commandId", "text", "type"])
        XCTAssertEqual(Set(try payload(cancel).keys), ["threadId", "runId", "commandId", "type"])
        var message: Object = ["id": "message-v2-queued", "threadId": "thread-v2", "role": "user",
                               "runId": queued.id.rawValue, "streaming": false, "text": "changed"]
        message["context"] = ["guest": [:] as Object]
        try event("message.updated", message, to: &timeline)
        XCTAssertFalse(edit.matches(timeline))
        XCTAssertFalse(cancel.matches(timeline))
        XCTAssertNil(timeline.queuedMessages.first?.edit("overwrite"))
        try event("run.updated", ["id": queued.id.rawValue, "threadId": "thread-v2", "ordinal": 3,
                                  "userMessageId": "message-v2-queued", "status": "running"], to: &timeline)
        XCTAssertTrue(timeline.queuedMessages.isEmpty)
        XCTAssertFalse(cancel.matches(timeline))
    }

    func testApprovalUsesOfferedDecisionsAndFeedbackOnlyForLiveDecline() throws {
        var timeline = try fixture()
        let initial = try XCTUnwrap(timeline.pendingRequests.first { !$0.isQuestion })
        let options = try XCTUnwrap(initial.approval?.choices)
        XCTAssertEqual(options.map(\.decision), ["accept", "decline"])
        XCTAssertNil(initial.decide(options[0], feedback: "no"))
        let first = try payload(initial.decide(options[0]))
        XCTAssertEqual(first["decision"] as? String, "accept")
        XCTAssertNil(first["answers"])
        let capability: Object = ["type": "live", "providerSessionId": "test-session", "supportsFeedback": true]
        let request: Object = ["id": initial.id, "nodeId": "node-v2-approval", "kind": "command",
                               "status": "pending", "responseCapability": capability]
        try event("runtime-request.updated", request, to: &timeline)
        var item: Object = ["type": "approval_request", "threadId": "thread-v2", "requestId": initial.id,
                            "id": "item-v2-approval", "nodeId": "node-v2-approval", "requestKind": "command",
                            "options": [["decision": "decline", "label": "No", "warning": "Stops the action"],
                                        ["decision": "acceptAlways", "label": "Project", "scope": "project"],
                                        ["decision": "future", "label": "Unsupported"]]]
        try event("turn-item.updated", item, to: &timeline)
        let restricted = try XCTUnwrap(timeline.pendingRequests.first { $0.id == initial.id })
        let decline = try XCTUnwrap(restricted.approval?.choices.first)
        XCTAssertEqual(restricted.approval?.choices.count, 1)
        XCTAssertEqual(decline.warning, "Stops the action")
        XCTAssertNil(restricted.decide(options[0]))
        let refusal = try payload(restricted.decide(decline, feedback: "  revise  "))
        XCTAssertEqual(refusal["feedback"] as? String, "revise")
        item["options"] = [] as [Object]
        try event("turn-item.updated", item, to: &timeline)
        XCTAssertEqual(timeline.pendingRequests.first { $0.id == initial.id }?.approval?.choices.count, 0)
        item["options"] = nil
        try event("turn-item.updated", item, to: &timeline)
        XCTAssertEqual(timeline.pendingRequests.first { $0.id == initial.id }?.approval?.choices.count, 4)
    }

    func testMessageQuestionsKeepOptionValuesAndRejectPartialSelections() throws {
        var timeline = try fixture()
        let id = "request-v2-input"
        let options: [Object] = [["label": "A", "value": " a "], ["label": "B"]]
        let questions: [Object] = [
            ["id": "one", "header": "One", "question": "Pick", "options": options, "allowCustomAnswer": false],
            ["id": "many", "header": "Many", "question": "Select", "options": options,
             "multiSelect": true, "required": true, "minSelections": 2],
            ["id": "skip", "header": "Skip", "question": "Optional", "options": options, "required": false],
            ["id": "free", "header": "Free", "question": "Details", "options": [], "initialAnswer": "initial"],
            ["id": "empty", "header": "Empty", "question": "More", "options": [], "required": false],
            ["id": "none", "header": "None", "question": "Extra", "options": options, "multiSelect": true, "required": false]
        ]
        let item: Object = ["type": "user_input_request", "threadId": "thread-v2", "requestId": id,
                            "id": "item-v2-input", "nodeId": "node-v2-input", "questions": questions]
        try event("turn-item.updated", item, to: &timeline)
        var request: Object = ["id": id, "nodeId": "node-v2-input", "kind": "user_input", "status": "pending",
                               "responseCapability": ["type": "message"]]
        try event("runtime-request.updated", request, to: &timeline)
        let input = try XCTUnwrap(timeline.pendingRequests.first { $0.isQuestion })
        XCTAssertEqual(input.mode, .message)
        let one = try XCTUnwrap(input.questions.first { $0.id == "one" })
        let many = try XCTUnwrap(input.questions.first { $0.id == "many" })
        var single = QuestionDraft(for: one)
        single.write("not permitted", in: one)
        XCTAssertTrue(single.text.isEmpty)
        single.select(one.options[0], in: one)
        var multi = QuestionDraft(for: many)
        multi.select(many.options[1], in: many)
        multi.write("not enough", in: many)
        XCTAssertNil(input.answer([one.id: single, many.id: multi]))
        multi.select(many.options[0], in: many)
        let drafts = [one.id: single, many.id: multi]
        let command = try payload(input.answer(drafts))
        XCTAssertEqual(command["type"] as? String, "runtime-request.respond")
        XCTAssertEqual(command["requestId"] as? String, id)
        XCTAssertNil(command["decision"])
        let answers = try XCTUnwrap(command["answers"] as? Object)
        XCTAssertEqual(answers["one"] as? String, " a ")
        XCTAssertEqual(answers["many"] as? [String], ["B", " a "])
        XCTAssertNil(answers["skip"])
        XCTAssertEqual(answers["free"] as? String, "initial")
        XCTAssertEqual(answers["empty"] as? String, "")
        XCTAssertEqual(answers["none"] as? [String], [])
        request["responseCapability"] = ["type": "not_resumable", "reason": "closed"]
        try event("runtime-request.updated", request, to: &timeline)
        let closed = try XCTUnwrap(timeline.pendingRequests.first { $0.isQuestion })
        XCTAssertEqual(closed.mode, .unavailable("closed"))
        XCTAssertNil(closed.answer(drafts))
    }

    func testTerminalRequestSurvivesOldCardEventAndReplacementWindow() throws {
        var timeline = try fixture()
        let id = "request-v2-input"
        var request: Object = ["id": id, "nodeId": "other", "status": "pending", "kind": "user_input",
                               "responseCapability": ["type": "live", "providerSessionId": "session"]]
        try event("runtime-request.updated", request, to: &timeline)
        XCTAssertTrue(timeline.missingInteractionDetails)
        XCTAssertTrue(timeline.pendingRequests.first { $0.isQuestion }?.questions.isEmpty == true)
        request["nodeId"] = "node-v2-input"
        request["status"] = "expired"
        try event("runtime-request.updated", request, to: &timeline)
        request["status"] = "pending"
        try event("runtime-request.updated", request, to: &timeline)
        let old = try fixture()
        let original = try XCTUnwrap(old.pendingRequests.first { $0.isQuestion })
        let question = try XCTUnwrap(original.questions.first)
        var draft = QuestionDraft(for: question)
        draft.select(question.options[0], in: question)
        let command = try XCTUnwrap(original.answer([question.id: draft]))
        XCTAssertFalse(command.matches(timeline))
        XCTAssertEqual(timeline.requestStatus(id), "expired")
        XCTAssertEqual(timeline.rows.first { $0.requestId == id }?.status, "expired")
        XCTAssertEqual(timeline.pendingRequestCount, 1)
        let replacement = try JSONDecoder().decode(ThreadBoundedSnapshot.self, from: Data(#"""
        {"snapshotSequence":104,"historyCursor":null,"hasMoreHistory":false,"latestLocalTurnOrdinal":null,
         "projection":{"thread":{"id":"thread-v2","projectId":"project-v2","title":"Fixture"},"messages":[],"visibleTurnItems":[],
          "runtimeRequests":[{"id":"request-v2-input","kind":"user_input","status":"pending"}]}}
        """#.utf8))
        try timeline.apply(.snapshot(replacement))
        XCTAssertEqual(timeline.requestStatus(id), "expired")
        XCTAssertEqual(timeline.pendingRequestCount, 0)
    }

    func testDesktopFirstEditAndResponseOutsideWindowPreventWrites() async throws {
        let host = InteractionHost()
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
        let ready = expectation(description: "已同步")
        let listener = Task {
            try await workspace.run { update in
                if update.phase == .synchronized && update.timeline?.interactionRevision == 0 { ready.fulfill() }
            }
        }
        defer { listener.cancel() }
        await fulfillment(of: [ready], timeout: 3)
        let original = try XCTUnwrap(initial.queuedMessages.first)
        let approval = try XCTUnwrap(initial.pendingRequests.first)
        let choice = try XCTUnwrap(approval.approval?.choices.first)
        let edit = try XCTUnwrap(original.edit("mobile"))
        let answer = try XCTUnwrap(approval.decide(choice))
        await host.desktopActs()
        do {
            try await workspace.perform(edit, scope: scope, windowID: initial.windowID)
            XCTFail("不能覆盖另一端刚改过的排队项")
        } catch T3Error.queueChanged {}
        do {
            try await workspace.perform(answer, scope: scope, windowID: initial.windowID)
            XCTFail("不能重复处理已答复的请求")
        } catch T3Error.requestChanged {}
        let current = try await workspace.checkInteractions([], scope: scope, windowID: initial.windowID)
        XCTAssertEqual(current.requestStatus(approval.id), "resolved")
        XCTAssertEqual(current.queuedMessages.first?.text, "desktop")
        XCTAssertEqual(current.sequence, initial.sequence)
        let details = await host.details
        XCTAssertEqual(details, 1)
    }
}

actor InteractionHost: HTTPTransport {
    let base = TestHost()
    private var changed = false
    private(set) var details = 0
    func desktopActs() { changed = true }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = try XCTUnwrap(request.url)
        if !url.path.contains("/orchestration/threads/") { return try await base.send(request) }
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-t3-orchestration-protocol"), "2")
        let full = url.path.hasSuffix("/threads/t1")
        if full { details += 1 }
        let runtime = changed && !full ? "" : #"""
        {"id":"req","kind":"command","nodeId":"n","status":"\#(changed ? "resolved" : "pending")",
         "responseCapability":{"type":"live","providerSessionId":"s"}}
        """#
        let body = #"""
        {"snapshotSequence":\#(changed ? 12 : 8),"historyCursor":null,"hasMoreHistory":false,"latestLocalTurnOrdinal":null,
         "projection":{"thread":{"id":"t1","projectId":"p1","title":"Fixture"},"visibleTurnItems":[],
          "messages":[{"id":"m","threadId":"t1","role":"user","runId":"r","text":"\#(changed ? "desktop" : "before")","streaming":false}],
          "runs":[{"id":"r","threadId":"t1","ordinal":4,"userMessageId":"m","status":"queued"}],
          "runtimeRequests":[\#(runtime)],"turnItems":[{"id":"a","threadId":"t1","type":"approval_request",
           "requestId":"req","requestKind":"command","nodeId":"n","prompt":"Confirm?"}]}}
        """#
        let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
        return (Data(body.utf8), response)
    }
}
