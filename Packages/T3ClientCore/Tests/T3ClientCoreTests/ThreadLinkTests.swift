import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import T3ClientCore

final class ThreadLinkTests: XCTestCase {
    private func link(_ href: String) throws -> ThreadLink {
        try ThreadLink(XCTUnwrap(URL(string: href)), environment: "a")
    }

    func testWrittenIDWinsAndFallbackDecodesOnlyOnce() throws {
        let shell = try JSONDecoder().decode(ShellSnapshot.self, from: LinkHost.snapshot)
        let child = try XCTUnwrap(link("t3-thread://v2/a/thread:delegated-task:job%3Aone").resolve(in: shell))
        XCTAssertEqual(child.id.rawValue, "thread:delegated-task:job%3Aone")
        XCTAssertTrue(child.isSubagent)
        XCTAssertFalse(child.isProviderNativeSubagent)
        XCTAssertEqual(child.parentID(in: "a")?.rawValue, "t1")
        XCTAssertEqual(try link("t3-thread://v1/thread%3Adelegated-task%3Ajob%253Aone").resolve(in: shell), child)
        XCTAssertNil(try link("t3-thread://v1/thread%253Adelegated-task%253Ajob%25253Aone").resolve(in: shell))
        XCTAssertEqual(try link("t3-thread://v2/a/archive/part").resolve(in: shell)?.id.rawValue, "archive/part")
        XCTAssertEqual(shell.listedThreads(archived: false).map(\.id.rawValue), ["t1"])
        XCTAssertTrue(shell.listedThreads(archived: true).isEmpty)
        XCTAssertNil(child.attention(after: nil))
    }

    func testOtherEnvironmentAndMalformedLinksAreRejected() throws {
        XCTAssertThrowsError(try link("t3-thread://v2/elsewhere/t1")) {
            XCTAssertEqual($0 as? T3Error, .otherThreadEnvironment)
        }
        for href in ["t3-thread://v1/", "t3-thread://v2/a", "t3-thread://v2/a/", "t3-thread://v2//t1",
                     "t3-thread://v3/a/t1", "t3-thread://v2:80/a/t1", "t3-thread://v2/a/t1?x=y",
                     "t3-thread://v2/a/t1#part", "https://v2/a/t1", "t3file://thread/path"] {
            XCTAssertThrowsError(try link(href), href) { XCTAssertEqual($0 as? T3Error, .invalidThreadLink) }
        }
    }

    func testProviderSubagentIsReadableWithoutRunControls() throws {
        let shell = try JSONDecoder().decode(ShellSnapshot.self, from: LinkHost.snapshot)
        let child = try XCTUnwrap(link("t3-thread://v2/a/thread:delegated-task:job:one").resolve(in: shell))
        XCTAssertTrue(child.isProviderNativeSubagent)
        let data = Data(#"""
        {"snapshotSequence":7,"historyCursor":null,"hasMoreHistory":false,"latestLocalTurnOrdinal":1,
         "projection":{"thread":{"id":"thread:delegated-task:job:one","projectId":"p2","title":"子会话"},
         "messages":[{"id":"answer","threadId":"thread:delegated-task:job:one","role":"assistant","text":"完成","streaming":false}],
         "visibleTurnItems":[]}}
        """#.utf8)
        var timeline = ThreadTimeline(snapshot: try JSONDecoder().decode(ThreadBoundedSnapshot.self, from: data))
        XCTAssertEqual(timeline.rows.first?.text, "完成")
        let controls = timeline.controls(in: shell)
        XCTAssertFalse(controls.archived)
        XCTAssertFalse(controls.canStart)

        let running = Data(#"""
        {"id":"run","threadId":"thread:delegated-task:job:one","ordinal":2,"status":"running"}
        """#.utf8)
        try timeline.apply(.event(8, child.id, .run(JSONDecoder().decode(ThreadRun.self, from: running))))
        XCTAssertEqual(timeline.activeRunId?.rawValue, "run")
        XCTAssertFalse(timeline.controls(in: shell).canQueue)
        XCTAssertNil(timeline.controls(in: shell).activeRunId)

        let queued = Data(#"""
        {"id":"later","threadId":"thread:delegated-task:job:one","ordinal":3,"status":"queued","userMessageId":"next"}
        """#.utf8)
        let message = Data(#"""
        {"id":"next","threadId":"thread:delegated-task:job:one","runId":"later","role":"user","text":"继续检查","streaming":false}
        """#.utf8)
        try timeline.apply(.event(9, child.id, .run(JSONDecoder().decode(ThreadRun.self, from: queued))))
        try timeline.apply(.event(10, child.id, .message(JSONDecoder().decode(ThreadMessage.self, from: message))))
        let cancel = try XCTUnwrap(timeline.queuedMessages.first?.cancel())
        XCTAssertTrue(cancel.matches(timeline))
        XCTAssertFalse(timeline.matches(cancel, in: shell))
    }

    @MainActor
    func testRefreshFindsNewSubagentAndReturnsOnSameConnection() async throws {
        let host = LinkHost()
        let service = T3Service(transport: host, proofs: TestProofs(), now: { Date(timeIntervalSince1970: 100) })
        let pairing = try PairingLink("https://desktop.example/office/pair#token=" + UUID().uuidString)
        let authorization = try await service.authorize(service.inspect(pairing), access: .readOnly)
        let vault = TestVault()
        try authorization.persist(in: vault)
        let session = EnvironmentSession(profile: authorization.profile, vault: vault, service: service)
        var cached = try JSONDecoder().decode(ShellSnapshot.self, from: LinkHost.snapshot)
        cached.snapshotSequence -= 1
        cached.threads.removeAll(where: \.isSubagent)
        let parent = try XCTUnwrap(cached.threads.first)
        let scope = DeliveryScope(profile: authorization.profile, threadId: parent.id)
        let target = try link("t3-thread://v2/a/thread:delegated-task:job%3Aone")
        XCTAssertNil(target.resolve(in: cached))
        let socket = SwitchSocket()
        let live = LiveWorkspace(session: session, shell: cached, timeline: nil) { _ in socket }
        let ready = expectation(description: "列表已同步")
        let opened = expectation(description: "主会话已打开")
        let childOpened = expectation(description: "子会话已同步")
        let returned = expectation(description: "回到主会话")
        let first = UUID(), child = UUID(), back = UUID()
        var originalWindow: UUID?
        let listener = Task {
            try await live.run { update in
                guard update.phase == .synchronized else { return }
                switch update.selectionID {
                case nil: ready.fulfill()
                case first:
                    guard originalWindow == nil else { return }
                    originalWindow = update.timeline?.windowID
                    opened.fulfill()
                case child:
                    XCTAssertEqual(update.timeline?.threadId.rawValue, "thread:delegated-task:job%3Aone")
                    XCTAssertEqual(update.timeline?.sequence, 8)
                    XCTAssertEqual(update.timeline?.rows.last?.text, "正在核对")
                    XCTAssertTrue(update.timeline?.rows.last?.streaming == true)
                    childOpened.fulfill()
                case back:
                    XCTAssertEqual(update.timeline?.threadId, parent.id)
                    XCTAssertNotEqual(update.timeline?.windowID, originalWindow)
                    returned.fulfill()
                default: XCTFail("收到其他选择的投影")
                }
            }
        }
        defer { listener.cancel() }
        await fulfillment(of: [ready], timeout: 4)
        try await live.openThread(parent, selectionID: first, restoring: nil)
        await fulfillment(of: [opened], timeout: 4)
        let window = try XCTUnwrap(originalWindow)
        let fresh = try await live.refreshShell(for: scope, windowID: window)
        let listing = try XCTUnwrap(target.resolve(in: fresh))
        try await live.openThread(listing, selectionID: child, restoring: nil)
        await fulfillment(of: [childOpened], timeout: 4)
        let fromChild = try XCTUnwrap(listing.parentID(in: scope.environmentId).flatMap(fresh.thread))
        try await live.openThread(fromChild, selectionID: back, restoring: nil)
        await fulfillment(of: [returned], timeout: 4)
        do {
            _ = try await live.refreshShell(for: scope, windowID: window)
            XCTFail("已离开的阅读窗口不能再次发起刷新")
        } catch T3Error.threadMismatch {}
        let counts = await host.base.counts
        let subscriptions = await socket.shellCount
        XCTAssertEqual(counts.shells, 1)
        XCTAssertEqual(subscriptions, 1)
    }
}

private struct LinkHost: HTTPTransport {
    let base = TestHost()
    static let snapshot = Data(#"""
    {"snapshotSequence":89,"projects":[{"id":"p1","title":"项目","workspaceRoot":"/one"},
      {"id":"p2","title":"项目","workspaceRoot":"/two"}],
     "threads":[{"id":"t1","projectId":"p1","title":"主会话","status":"idle","updatedAt":"test"},
      {"id":"thread:delegated-task:job%3Aone","projectId":"p2","title":"子会话","status":"running","updatedAt":"test",
       "creationSource":"mcp","lineage":{"parentThreadId":"t1","relationshipToParent":"subagent"}},
      {"id":"thread:delegated-task:job:one","projectId":"p2","title":"子会话","status":"idle","updatedAt":"test",
       "creationSource":"provider","lineage":{"parentThreadId":"t1","relationshipToParent":"subagent"}}],
     "archivedThreads":[{"id":"archive/part","projectId":"p1","title":"归档","status":"completed","updatedAt":"test",
       "delegatedFrom":{"environmentId":"a","threadId":"t1"}}]}
    """#.utf8)

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let result = try await base.send(request)
        if request.url?.path.hasSuffix("/api/orchestration/shell") == true { return (Self.snapshot, result.1) }
        return result
    }
}
