import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import T3ClientCore

final class M5Tests: XCTestCase {
    private typealias Object = [String: Any]

    private func fixture(_ name: String) throws -> Data {
        #if SWIFT_PACKAGE
        let bundle = Bundle.module
        #else
        let bundle = Bundle(for: M5Tests.self)
        #endif
        let url = try XCTUnwrap(bundle.url(forResource: name, withExtension: "json"))
        return try Data(contentsOf: url)
    }

    private func decode<T: Decodable>(_ name: String) throws -> T {
        try JSONDecoder().decode(T.self, from: fixture(name))
    }

    private func object(_ name: String) throws -> Object {
        try XCTUnwrap(JSONSerialization.jsonObject(with: fixture(name)) as? Object)
    }

    func testHistoricalStreamsConvergeWithBothReferenceSnapshots() throws {
        var shell: ShellSnapshot = try decode("v2-shell-snapshot")
        let initialShell: ShellChange = try decode("v2-shell-stream-snapshot")
        guard case .snapshot(let streamed) = initialShell else { return XCTFail("首帧缺少项目列表") }
        XCTAssertEqual(shell, streamed)
        let updates: [ShellChange] = try decode("v2-shell-stream-updates")
        for change in updates { try shell.apply(change) }
        XCTAssertEqual(shell.snapshotSequence, 104)
        XCTAssertTrue(shell.threads.isEmpty)
        XCTAssertEqual(shell.archivedThreads.map(\.id.rawValue), ["thread-v2"])

        var timeline = ThreadTimeline(snapshot: try decode("v2-thread-bounded-snapshot"))
        let initialRows = timeline.rows
        try timeline.apply(decode("v2-thread-stream-snapshot"))
        XCTAssertEqual(timeline.rows, initialRows)
        XCTAssertEqual(timeline.sequence, 100)
        let earlier = try XCTUnwrap(timeline.nextPage)
        let events: [ThreadChange] = try decode("v2-thread-stream-events")
        for change in events { try timeline.apply(change) }
        let fresh = ThreadTimeline(snapshot: try decode("v2-thread-after-events-snapshot"))
        XCTAssertTrue(timeline.synchronized)
        XCTAssertEqual(timeline.sequence, fresh.sequence)
        XCTAssertEqual(timeline.rows, fresh.rows)
        XCTAssertEqual(timeline.requestStatus("request-v2-approval"), "resolved")
        XCTAssertEqual(timeline.pendingRequests.map(\.id), ["request-v2-input"])
        XCTAssertTrue(timeline.queuedMessages.isEmpty)
        XCTAssertTrue(try timeline.prepend(decode("v2-thread-older-history"), for: earlier))
        let full = ThreadTimeline(snapshot: try decode("v2-thread-with-history-snapshot"))
        XCTAssertEqual(timeline.sequence, 109)
        XCTAssertNil(timeline.nextPage)
        XCTAssertEqual(timeline.rows, full.rows)
        XCTAssertEqual(Set(timeline.rows.map(\.id)).count, 10)
    }

    func testHistoricalCommandsAndRequiredIDs() throws {
        let timeline = ThreadTimeline(snapshot: try decode("v2-thread-bounded-snapshot"))
        let item = try XCTUnwrap(timeline.queuedMessages.first)
        let approval = try XCTUnwrap(timeline.pendingRequests.first { !$0.isQuestion })
        let choice = try XCTUnwrap(approval.approval?.choices.first { $0.decision == "accept" })
        let commands = [("v2-approval-command", approval.decide(choice)), ("v2-queue-cancel-command", item.cancel())]
        for (name, command) in commands {
            var expected = try object(name)
            let actual = try XCTUnwrap(command)
            expected["commandId"] = actual.commandId.rawValue
            let data = try JSONEncoder().encode(actual)
            XCTAssertEqual(try JSONSerialization.jsonObject(with: data) as? NSDictionary, expected as NSDictionary)
        }
        let queued: MessageDispatch = try decode("v2-queue-send-command")
        XCTAssertEqual(queued.dispatchMode.type, .queueAfterActive)
        XCTAssertNil(queued.explicitQueue)
        XCTAssertEqual(try JSONDecoder().decode(MessageDispatch.self, from: JSONEncoder().encode(queued)), queued)
        var fields = try object("v2-send-command")
        fields["modelSelection"] = nil
        fields["deliveryIntent"] = nil
        let minimal = try JSONDecoder().decode(MessageDispatch.self, from: JSONSerialization.data(withJSONObject: fields))
        XCTAssertNil(minimal.modelSelection)
        XCTAssertNil(minimal.deliveryIntent)
        for invalid in [nil, " ", " leading", "trailing "] as [String?] {
            fields["messageId"] = invalid
            let data = try JSONSerialization.data(withJSONObject: fields)
            XCTAssertThrowsError(try JSONDecoder().decode(MessageDispatch.self, from: data))
        }
    }

    func testCurrentShellSnapshotReceiptAndFineGrainedDenials() throws {
        let current = try object("current-v2")
        func data(_ key: String) throws -> Data {
            try JSONSerialization.data(withJSONObject: XCTUnwrap(current[key]))
        }
        let shell = try JSONDecoder().decode(ShellSnapshot.self, from: data("shell"))
        let snapshot = try JSONDecoder().decode(ThreadBoundedSnapshot.self, from: data("snapshot"))
        let timeline = ThreadTimeline(snapshot: snapshot)
        XCTAssertEqual(shell.thread(timeline.threadId)?.projectId, timeline.projectId)
        XCTAssertEqual(timeline.runStatus, "preparing")
        XCTAssertEqual(timeline.rows.map(\.kind), [.user, .activity])
        let message = MessageDispatch(commandId: CommandID("current-command")!, threadId: timeline.threadId,
                                      messageId: MessageID("user-m5")!, text: "isolated-fixture", mode: .deferStart)
        XCTAssertEqual(timeline.confirmedUserMessageIDs, [message.messageId])
        var routes = RPCSubscriptions()
        _ = try routes.start(.command(message.commandId), message)
        guard case .receipt(let id, .success(let sequence)) = try routes.decode(data("accepted")) else {
            return XCTFail("成功回执未送到原请求")
        }
        XCTAssertEqual(id, message.commandId)
        XCTAssertEqual(sequence, timeline.sequence)
        XCTAssertEqual(sequence, shell.snapshotSequence)
        let denial = try data("denied")
        guard case .receipt(_, .failure(.operateDenied)) = try routes.decode(denial) else {
            return XCTFail("只读会话应立即降权")
        }
        let detail = Data(#"""
        {"_tag":"Exit","requestId":"1","exit":{"_tag":"Failure","cause":[{"error":{
          "_tag":"EnvironmentAuthorizationError","requiredScope":"orchestration:operate","requiredPermission":"settings:write"}}]}}
        """#.utf8)
        guard case .receipt(_, .failure(.commandRejected)) = try routes.decode(detail) else {
            return XCTFail("细分权限不足不能撤销整个线程的操作权限")
        }
        let revoked = Data(#"""
        {"_tag":"Exit","requestId":"1","exit":{"_tag":"Failure","cause":[{"error":{
          "_tag":"EnvironmentAuthorizationError","requiredScope":"orchestration:read"}}]}}
        """#.utf8)
        guard case .receipt(_, .failure(.readDenied)) = try routes.decode(revoked) else { return XCTFail("读权限已失效") }
        var reading = RPCSubscriptions()
        _ = try reading.start(.shell, SubscribeShell(afterSequence: 11))
        guard case .exit(.shell, .readDenied) = try reading.decode(revoked) else { return XCTFail("应终止读取") }
    }

    @MainActor
    func testToolDenialsPropagateByScopeToLiveWorkspace() async throws {
        for source in [TerminalList.method, SubscribePreviews.method, PreviewList.method, "terminal-only"] {
            let host = ToolHost()
            await host.base.base.set(.device)
            let vault = TestVault()
            let service = T3Service(transport: host, proofs: TestProofs(), now: { Date(timeIntervalSince1970: 100) })
            let link = try PairingLink("https://desktop.example/office/pair#token=" + UUID().uuidString)
            let auth = try await service.authorize(service.inspect(link), access: .interactive, tools: .init(terminal: .read))
            try auth.persist(in: vault)
            let session = EnvironmentSession(profile: auth.profile, vault: vault, service: service)
            let shell = try await session.shell().snapshot
            let listing = try XCTUnwrap(shell.threads.first)
            let timeline = ThreadTimeline(snapshot: try await session.thread(listing).snapshot)
            let target = ReviewTarget(profile: auth.profile, windowID: timeline.windowID, project: shell.projects[0], thread: listing)
            let local = source == "terminal-only"
            let denied = local ? "terminal:read" : "orchestration:read"
            let failure = Data(#"""
            {"_tag":"Exit","exit":{"_tag":"Failure","cause":[{"error":{"_tag":"EnvironmentAuthorizationError",
            "requiredPermission":"\#(denied)"}}]}}
            """#.utf8)
            let socket = DenialSocket(denial: failure, method: local ? TerminalList.method : source)
            let live = LiveWorkspace(session: session, shell: shell, timeline: timeline) { _ in socket }
            let ready = expectation(description: "工具可读")
            let done = expectation(description: source)
            let listener = Task {
                do {
                    try await live.run { update in
                        guard update.phase == .synchronized else { return }
                        if update.access?.canReadTerminal == true { ready.fulfill() }
                        else if local {
                            XCTAssertEqual(update.access?.canOperate, true)
                            done.fulfill()
                        }
                    }
                } catch is CancellationError {} catch {
                    XCTAssertFalse(local)
                    XCTAssertEqual(error as? T3Error, source == PreviewList.method ? .sessionRevoked : .readDenied)
                    done.fulfill()
                }
            }
            defer { listener.cancel() }
            await fulfillment(of: [ready], timeout: 3)
            if local || source == TerminalList.method {
                let output = try await live.terminals(target, preferred: nil)
                await fulfillment(of: [done], timeout: 3)
                withExtendedLifetime(output) {}
            } else {
                let tab = PreviewTab(id: "tab", origin: "http://localhost:3000", failed: false, target: target)
                do {
                    try await live.streamPreview(tab, connect: { _ in throw T3Error.invalidResponse }, receive: { _ in false })
                    XCTFail("拒绝时应终止预览")
                } catch {}
                await fulfillment(of: [done], timeout: 3)
            }
        }
    }

    func testRejectedWriteStaysReadOnlyAcrossShellReplacement() async throws {
        let response = try XCTUnwrap(object("current-v2")["denied"] as? Object)
        let socket = DenialSocket(denial: try JSONSerialization.data(withJSONObject: response))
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
        let workspace = LiveWorkspace(session: session, shell: shell, timeline: initial) { _ in socket }
        let ready = expectation(description: "首轮订阅已同步")
        let refreshed = expectation(description: "重新取列表后保持只读")
        let listener = Task {
            try await workspace.run { update in
                guard update.phase == .synchronized else { return }
                if update.shell.snapshotSequence == 89 {
                    XCTAssertEqual(update.access?.canOperate, false)
                    refreshed.fulfill()
                } else if update.access?.canOperate == true { ready.fulfill() }
            }
        }
        defer { listener.cancel() }
        await fulfillment(of: [ready], timeout: 3)
        let cancel = try XCTUnwrap(initial.queuedMessages.first?.cancel())
        do {
            try await workspace.perform(cancel, scope: scope, windowID: initial.windowID)
            XCTFail("服务端已拒绝")
        } catch T3Error.operateDenied {}
        await fulfillment(of: [refreshed], timeout: 3)
        do {
            try await workspace.perform(cancel, scope: scope, windowID: initial.windowID)
            XCTFail("降权后应在本机阻止再次写入")
        } catch T3Error.operateDenied {}
    }
}

private struct ToolHost: HTTPTransport {
    let base = InteractionHost()

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = try XCTUnwrap(request.url)
        if url.path.hasSuffix("/websocket-ticket/media") {
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 401, httpVersion: nil, headerFields: nil))
            return (Data(#"{"credentialFailureReason":"session_revoked"}"#.utf8), response)
        }
        let result = try await base.send(request)
        var body = try XCTUnwrap(JSONSerialization.jsonObject(with: result.0) as? [String: Any])
        if url.path.hasSuffix("/environment") { body["capabilities"] = ["serverBrowser": true] }
        if body["authenticated"] as? Bool == true {
            body["permissions"] = ["orchestration:read", "orchestration:operate", "terminal:read"]
        }
        return (try JSONSerialization.data(withJSONObject: body), result.1)
    }
}

private struct DenialSocket: RPCSocket {
    let denial: Data
    let method: String
    private let incoming = AsyncStream<Data>.makeStream()

    init(denial: Data, method: String = MessageDispatch.method) {
        self.denial = denial
        self.method = method
    }

    func send(_ data: Data) async throws {
        let frame = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        guard frame["_tag"] as? String == "Request" else { return }
        let id = try XCTUnwrap(frame["id"] as? String)
        let tag = frame["tag"] as? String
        if tag == PreviewList.method {
            let value = #"""
            {"_tag":"Exit","requestId":"\#(id)","exit":{"_tag":"Success","value":{"serverEpoch":"one","revision":1,
             "sessions":[{"threadId":"t1","tabId":"tab","runtime":"server","navStatus":{"_tag":"Success","url":"http://localhost:3000/"}}]}}}
            """#
            incoming.continuation.yield(Data(value.utf8))
        } else if tag == method {
            XCTAssertEqual(id, "3", "降权后仍发送了第二条命令")
            var error = try XCTUnwrap(JSONSerialization.jsonObject(with: denial) as? [String: Any])
            error["requestId"] = id
            incoming.continuation.yield(try JSONSerialization.data(withJSONObject: error))
            if method == MessageDispatch.method {
                incoming.continuation.yield(Data(#"{"_tag":"Chunk","requestId":"1","values":[{"kind":"snapshot-required"}]}"#.utf8))
            }
        } else if tag != SubscribePreviews.method {
            var values: [[String: Any]] = [["kind": "synchronized"]]
            if id == "4" { values.insert(["kind": "cursor", "sequence": 89], at: 0) }
            let reply: [String: Any] = ["_tag": "Chunk", "requestId": id, "values": values]
            incoming.continuation.yield(try JSONSerialization.data(withJSONObject: reply))
        }
    }

    func receive() async throws -> Data {
        var iterator = incoming.stream.makeAsyncIterator()
        guard let data = await iterator.next() else { throw T3Error.network }
        return data
    }

    func close() { incoming.continuation.finish() }
}
