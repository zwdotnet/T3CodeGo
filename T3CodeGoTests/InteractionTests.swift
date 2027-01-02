import AgentAppCore
import Combine
import Foundation
import UserNotifications
import XCTest
@testable import T3ClientCore

final class InteractionTests: XCTestCase {
    @MainActor
    func testNotificationChoicesRequireUnlockAndSubmitOnlyOnce() async throws {
        let fixture = try await DeliveryFixture()
        defer { fixture.cleanUp() }
        let channel = try InteractionProbe()
        let store = InteractionStore()
        store.select(fixture.scope)
        let listing = try JSONDecoder().decode(ThreadListing.self, from: Data(#"""
        {"id":"t1","projectId":"p1","title":"Fixture","status":"waiting","updatedAt":"2026-01-01T00:00:00Z",
         "pendingRuntimeRequest":{"id":"check","kind":"command"}}
        """#.utf8))
        let summary = try XCTUnwrap(listing.pendingRuntimeRequest)
        try channel.event(#"""
        {"type":"runtime-request.updated","threadId":"t1","payload":{"id":"check","kind":"command","nodeId":"c",
          "status":"pending","responseCapability":{"type":"live","providerSessionId":"demo"}}}
        """#)
        let item = #"""
        {"type":"turn-item.updated","threadId":"t1","payload":{"id":"step","type":"approval_request","threadId":"t1",
          "requestKind":"command","nodeId":"c","requestId":"check","prompt":"original","options":[
          {"decision":"accept","label":"Once"},{"decision":"acceptForSession","label":"Session","warning":"Review"},
          {"decision":"acceptAlways","label":"Always"},{"decision":"decline","label":"No"}]}}
        """#
        try channel.event(item)
        channel.publish(to: store, fixture: fixture)
        let request = try XCTUnwrap(store.requests.first { $0.id == "check" })
        let approval = try XCTUnwrap(NotificationApproval(scope: fixture.scope, summary: summary, request: request, canOperate: true))
        XCTAssertEqual(approval.choices, ["once", "deny"])
        let categories = NotificationActionManager.approvalCategories(openForApproval: true)
        let identifier = NotificationActionManager.categoryId(for: approval.choices)
        let category = try XCTUnwrap(categories.first { $0.identifier == identifier })
        XCTAssertEqual(category.actions.map(\.identifier), [NotificationActionManager.actionAllowOnce, NotificationActionManager.actionDeny])
        XCTAssertEqual(categories.count, 8)
        for action in categories.flatMap(\.actions) {
            XCTAssertTrue(action.options.contains([.authenticationRequired, .foreground]))
        }
        let context = ApprovalNotificationContext(serverId: fixture.connection.uuidString, profileName: "", sessionId: "t1",
                                                  approvalId: request.id, executionGeneration: nil, choices: approval.choices,
                                                  isCanonical: true, revision: approval.revision)
        store.submitNotification(context, choice: "session", thread: listing)
        try channel.event(item.replacingOccurrences(of: "original", with: "changed"))
        channel.publish(to: store, fixture: fixture)
        store.submitNotification(context, choice: "once", thread: listing)
        try channel.event(item)
        store.select(fixture.address(environment: "other"))
        store.update(channel.timeline, in: fixture.address(environment: "other"), shell: fixture.shell, canOperate: true, channel: channel)
        store.submitNotification(context, choice: "once", thread: listing)
        store.select(fixture.scope)
        channel.publish(to: store, fixture: fixture, writable: false)
        store.submitNotification(context, choice: "once", thread: listing)
        XCTAssertTrue(store.local.attempts.isEmpty)
        channel.publish(to: store, fixture: fixture)
        let submitted = expectation(description: "只交给原会话一次")
        let subscription = store.$local.first { $0.attempts[.request("check")]?.phase == .submitted }.sink { _ in submitted.fulfill() }
        defer { subscription.cancel() }
        store.submitNotification(context, choice: "once", thread: listing)
        store.submitNotification(context, choice: "once", thread: listing)
        await fulfillment(of: [submitted], timeout: 3)
        XCTAssertEqual(channel.sent.count, 1)
        XCTAssertTrue(store.requests.contains(request))
    }

    @MainActor
    func testQueueIsExplicitDurableAndNeverRetriesAsAnIdleSend() async throws {
        let fixture = try await DeliveryFixture()
        defer { fixture.cleanUp() }
        let store = fixture.composer
        let run = try JSONDecoder().decode(ThreadRun.self, from: Data(#"""
        {"id":"active","threadId":"t1","ordinal":1,"status":"waiting","userMessageId":"user"}
        """#.utf8))
        try fixture.timeline.apply(.event(6, fixture.timeline.threadId, .run(run)))
        fixture.update()
        store.edit("queue item", in: fixture.scope)
        XCTAssertFalse(store.canSend)
        XCTAssertTrue(store.canQueue)
        let accepted = expectation(description: "仅提交一次排队命令")
        let subscription = store.$submitted.first { !$0.isEmpty }.sink { _ in accepted.fulfill() }
        defer { subscription.cancel() }
        store.submit(in: fixture.scope)
        store.queue(in: fixture.scope, after: run.id)
        store.queue(in: fixture.scope, after: run.id)
        await fulfillment(of: [accepted], timeout: 3)
        let persisted = try await DeliveryStore(file: fixture.file).load(fixture.scope)
        let command = try XCTUnwrap(persisted.pending.first)
        XCTAssertEqual(command.dispatchMode.type, .queueAfterActive)
        XCTAssertEqual(command.explicitQueue, true)
        XCTAssertNil(command.deliveryIntent)
        XCTAssertEqual(fixture.channel.sent, [command])
        XCTAssertTrue(persisted.draft.text.isEmpty)
        let ended = try JSONDecoder().decode(ThreadRun.self, from: Data(#"""
        {"id":"active","threadId":"t1","ordinal":1,"status":"completed","userMessageId":"user"}
        """#.utf8))
        try fixture.timeline.apply(.event(7, fixture.timeline.threadId, .run(ended)))
        fixture.update()
        XCTAssertTrue(store.canStart)
        XCTAssertFalse(store.canDispatch(command))
    }

    @MainActor
    func testQuestionUploadIsSharedAndCannotSubmitWithoutCurrentFiles() async throws {
        let fixture = try await DeliveryFixture()
        defer { fixture.cleanUp() }
        let channel = try InteractionProbe()
        let store = InteractionStore()
        store.select(fixture.scope)
        channel.publish(to: store, fixture: fixture)
        let request = try XCTUnwrap(store.requests.first)
        let question = try XCTUnwrap(request.questions.first)
        var draft = QuestionDraft(for: question)
        draft.write("answer", in: question)
        var reply = store.reply(to: request)
        reply.answers[question.id] = draft
        store.updateReply(reply)
        let stale = try XCTUnwrap(request.answer(reply.answers))
        let inline = try XCTUnwrap(store.transfer(for: request, question: question.id))
        inline.beginLoading(1, selection: inline.selection)
        let panel = try XCTUnwrap(store.transfer(for: request, question: question.id))
        XCTAssertTrue(inline === panel)
        store.submit(stale, in: fixture.scope)
        XCTAssertTrue(store.local.attempts.isEmpty)
        let file = MessageDispatch.Attachment(type: .image, id: "question-file", name: "sample.png", mimeType: "image/png", sizeBytes: 64)
        let failed = expectation(description: "内联上传失败")
        let received = expectation(description: "面板重试接收同一文件")
        let failure = inline.$error.compactMap { $0 }.first().sink { _ in failed.fulfill() }
        defer { failure.cancel() }
        inline.start([.file(fixture.file)], existing: [], upload: { _, _ in throw T3Error.network },
                     received: { _ in XCTFail("失败时不能提交文件") })
        await fulfillment(of: [failed], timeout: 2)
        XCTAssertEqual(panel.pending.count, 1)
        store.submit(stale, in: fixture.scope)
        XCTAssertTrue(store.local.attempts.isEmpty)
        panel.start(panel.pending, existing: [], upload: { _, _ in file }) { uploaded in
            store.attach(uploaded, to: request, question: question.id, in: fixture.scope, from: panel)
            received.fulfill()
        }
        await fulfillment(of: [received], timeout: 2)
        XCTAssertFalse(store.awaitingFiles(request.id))
        store.submit(stale, in: fixture.scope)
        XCTAssertTrue(store.local.attempts.isEmpty)
        let current = store.reply(to: request)
        XCTAssertEqual(current.attachments[question.id], [file])
        let complete = try XCTUnwrap(request.answer(current.answers, attachments: current.attachments))
        store.submit(complete, in: fixture.scope)
        XCTAssertEqual(store.local.attempts[complete.target]?.command, complete)
        store.select(fixture.address(environment: "other"))
        store.attach(file, to: request, question: question.id, in: fixture.scope, from: inline)
        XCTAssertTrue(store.local.replies.isEmpty)
    }

    @MainActor
    func testLostReplyRequiresCheckAndReusesOneCommandUntilResolved() async throws {
        let fixture = try await DeliveryFixture()
        defer { fixture.cleanUp() }
        let channel = try InteractionProbe()
        let store = InteractionStore()
        store.select(fixture.scope)
        channel.publish(to: store, fixture: fixture)
        let request = try XCTUnwrap(store.requests.first)
        let question = try XCTUnwrap(request.questions.first)
        var draft = QuestionDraft(for: question)
        draft.write("  fixture answer  ", in: question)
        var reply = store.reply(to: request)
        reply.answers[question.id] = draft
        store.updateReply(reply)
        let command = try XCTUnwrap(request.answer(reply.answers))
        let target = command.target
        channel.failure = .network
        let lost = expectation(description: "丢回包")
        let checked = expectation(description: "人工核对仍为待处理")
        let retried = expectation(description: "原样重试已提交")
        let subscriptions = [
            store.$local.first { $0.attempts[target]?.phase == .uncertain }.sink { _ in lost.fulfill() },
            store.$local.first { $0.attempts[target]?.phase == .retryable }.sink { _ in checked.fulfill() },
            store.$local.first { $0.attempts[target]?.phase == .submitted }.sink { _ in retried.fulfill() }
        ]
        defer { subscriptions.forEach { $0.cancel() } }
        store.submit(command, in: fixture.scope)
        store.submit(command, in: fixture.scope)
        await fulfillment(of: [lost], timeout: 3)
        store.retry(target, in: fixture.scope)
        XCTAssertEqual(channel.sent, [command])
        store.select(fixture.address(environment: "other"))
        XCTAssertTrue(store.requests.isEmpty && store.local.targets.isEmpty)
        store.select(fixture.scope)
        channel.publish(to: store, fixture: fixture)
        XCTAssertEqual(store.reply(to: request).answers[question.id], draft)
        channel.failure = nil
        store.check()
        await fulfillment(of: [checked], timeout: 3)
        store.retry(target, in: fixture.scope)
        store.retry(target, in: fixture.scope)
        await fulfillment(of: [retried], timeout: 3)
        XCTAssertEqual(channel.sent, [command, command])
        XCTAssertEqual(store.requests.count, 1)
        XCTAssertFalse(store.canAct(target))
        store.disconnect()
        XCTAssertFalse(store.canOperate)
        try channel.event(#"{"type":"runtime-request.updated","threadId":"t1","payload":{"id":"q","kind":"user_input","status":"resolved"}}"#)
        channel.publish(to: store, fixture: fixture)
        XCTAssertTrue(store.requests.isEmpty)
        XCTAssertTrue(store.local.attempts.isEmpty && store.local.replies.isEmpty)
        XCTAssertEqual(channel.sent.count, 2)
    }

    @MainActor
    func testRejectedEditRetainsTextAcrossRemoteChangeAndPermissionLoss() async throws {
        let fixture = try await DeliveryFixture()
        defer { fixture.cleanUp() }
        let channel = try InteractionProbe()
        let store = InteractionStore()
        store.select(fixture.scope)
        channel.publish(to: store, fixture: fixture)
        let item = try XCTUnwrap(store.queue.first)
        store.beginEditing(item)
        store.edit("local edit", for: item.id)
        let command = try XCTUnwrap(item.edit("local edit"))
        channel.failure = .commandRejected
        let verified = expectation(description: "拒绝后核对队列")
        let subscription = store.$checking.dropFirst().first { !$0 }.sink { _ in verified.fulfill() }
        defer { subscription.cancel() }
        store.submit(command, in: fixture.scope)
        await fulfillment(of: [verified], timeout: 3)
        XCTAssertEqual(store.local.edits[item.id]?.text, "local edit")
        XCTAssertEqual(store.queue.first?.text, "before")
        try channel.event(#"""
        {"type":"message.updated","threadId":"t1","payload":{"id":"m","threadId":"t1","runId":"r",
         "role":"user","streaming":false,"text":"desktop edit"}}
        """#)
        channel.publish(to: store, fixture: fixture, writable: false)
        store.submit(command, in: fixture.scope)
        XCTAssertEqual(channel.sent, [command])
        XCTAssertFalse(try XCTUnwrap(store.queue.first).sameRevision(as: item))
        try channel.event(#"{"type":"run.updated","threadId":"t1","payload":{"id":"r","threadId":"t1","ordinal":1,"status":"running"}}"#)
        channel.publish(to: store, fixture: fixture)
        XCTAssertTrue(store.queue.isEmpty)
        XCTAssertEqual(store.detachedEdits.first?.text, "local edit")
        XCTAssertFalse(store.canAct(command.target))
    }
}

@MainActor
private final class InteractionProbe: InteractionCommands {
    var timeline: ThreadTimeline
    var sent: [InteractionCommand] = []
    var failure: T3Error?

    init() throws {
        let snapshot = try JSONDecoder().decode(ThreadBoundedSnapshot.self, from: Data(#"""
        {"snapshotSequence":5,"historyCursor":null,"hasMoreHistory":false,"latestLocalTurnOrdinal":null,
         "projection":{"thread":{"id":"t1","projectId":"p1","title":"Thread"},"visibleTurnItems":[],
          "messages":[{"id":"m","threadId":"t1","runId":"r","role":"user","streaming":false,"text":"before"}],
          "runs":[{"id":"r","threadId":"t1","userMessageId":"m","ordinal":1,"status":"queued"}],
          "runtimeRequests":[{"id":"q","kind":"user_input","status":"pending","nodeId":"n",
           "responseCapability":{"type":"live","providerSessionId":"s"}}],
          "turnItems":[{"id":"item","type":"user_input_request","threadId":"t1","requestId":"q","nodeId":"n",
           "questions":[{"id":"text","header":"Title","question":"Input","options":[]}]}]}}
        """#.utf8))
        timeline = ThreadTimeline(snapshot: snapshot)
        try timeline.apply(.synchronized)
    }

    func publish(to store: InteractionStore, fixture: DeliveryFixture, writable: Bool = true) {
        store.update(timeline, in: fixture.scope, shell: fixture.shell, canOperate: writable, channel: self)
    }

    func event(_ event: String) throws {
        let frame = #"{"kind":"event","sequence":\#(timeline.sequence + 1),"event":\#(event)}"#
        try timeline.apply(JSONDecoder().decode(ThreadChange.self, from: Data(frame.utf8)))
    }

    func perform(_ command: InteractionCommand, scope: DeliveryScope, windowID: UUID) async throws {
        sent.append(command)
        if let failure { throw failure }
    }

    func checkInteractions(_ targets: Set<InteractionID>, scope: DeliveryScope, windowID: UUID) async throws -> ThreadTimeline {
        timeline
    }
}
