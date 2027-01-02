import Foundation
import XCTest
@testable import T3ClientCore

final class DeveloperToolsTests: XCTestCase {
    private func profile(_ tools: DeveloperAccess? = nil, base: String = "https://studio.example:8000/team") throws -> ConnectionProfile {
        ConnectionProfile(id: UUID(), baseURL: try XCTUnwrap(URL(string: base)), environmentId: "fixture",
                          label: "测试电脑", serverVersion: "test", requestedAccess: .readOnly, developerAccess: tools)
    }

    private func target(_ profile: ConnectionProfile) throws -> ReviewTarget {
        let shell: ShellSnapshot = try decode(#"""
        {"snapshotSequence":1,"projects":[{"id":"p","title":"测试","workspaceRoot":"/repo"}],"archivedThreads":[],
         "threads":[{"id":"t","projectId":"p","title":"测试","status":"idle","updatedAt":"now"}]}
        """#)
        return ReviewTarget(profile: profile, windowID: UUID(), project: shell.projects[0], thread: shell.threads[0])
    }

    private func grant(_ profile: ConnectionProfile) throws -> SessionGrant {
        let response = TokenResponse(accessToken: UUID().uuidString, kind: .bearer, issuedType: TokenResponse.accessType,
                                     expiresIn: 600, scope: "orchestration:read")
        return try SessionGrant(profile: profile, response: response, key: nil, now: Date())
    }

    private func decode<T: Decodable>(_ source: String) throws -> T {
        try JSONDecoder().decode(T.self, from: Data(source.utf8))
    }

    func testOldProfileAndSeparateGrants() throws {
        let old = try profile()
        let data = try JSONEncoder().encode(old)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("developerAccess"))
        XCTAssertEqual(try JSONDecoder().decode(ConnectionProfile.self, from: data), old)
        let tools = DeveloperAccess(terminal: .interact, preview: true)
        XCTAssertEqual(tools.scopes, ["terminal:read", "terminal:operate", "preview:operate"])
        XCTAssertEqual(DeveloperAccess(terminal: .read).scopes, ["terminal:read"])
        let full: SessionState = try decode(#"""
        {"authenticated":true,"auth":{"sessionMethods":[]},"sessionMethod":"bearer-access-token",
         "permissions":["orchestration:read","terminal:read","terminal:operate","preview:operate"]}
        """#)
        let original = try full.access(for: grant(old))
        XCTAssertFalse(original.canReadTerminal || original.canOperateTerminal || original.canOperatePreview)
        let read = try full.access(for: grant(profile(DeveloperAccess(terminal: .read))))
        XCTAssertTrue(read.canReadTerminal)
        XCTAssertThrowsError(try WriteTerminal.permission.check(read))
        XCTAssertThrowsError(try PreviewOpen.permission.check(read))
        let interactive = try full.access(for: grant(profile(tools)))
        XCTAssertFalse(interactive.canOperate || interactive.canWriteGit)
        XCTAssertNoThrow(try OpenTerminal.permission.check(interactive))
        XCTAssertNoThrow(try PreviewOpen.permission.check(interactive))
        let reduced: SessionState = try decode(#"""
        {"authenticated":true,"auth":{"sessionMethods":[]},"sessionMethod":"bearer-access-token",
         "permissions":["orchestration:read","terminal:operate"],"scopes":["terminal:read","preview:operate"]}
        """#)
        let limited = try reduced.access(for: grant(profile(tools)))
        XCTAssertFalse(limited.canReadTerminal || limited.canOperateTerminal || limited.canOperatePreview)
        let expired: SessionState = try decode(#"{"authenticated":false,"auth":{"sessionMethods":[]},"permissions":[]}"#)
        XCTAssertThrowsError(try expired.access(for: grant(profile(tools)))) { XCTAssertEqual($0 as? T3Error, .sessionExpired) }
    }

    func testObserveAttachInterruptAndVoidReceipt() throws {
        let thread = try XCTUnwrap(ThreadID("t"))
        var rpc = RPCSubscriptions()
        let read = try rpc.start(.terminalOutput, ObserveTerminal(threadId: thread, terminalId: "one"))
        let encoded = String(decoding: read, as: UTF8.self)
        XCTAssertTrue(encoded.contains("terminal.observe"))
        XCTAssertFalse(encoded.contains("cols") || encoded.contains("cwd"))
        let interrupt = String(decoding: try XCTUnwrap(rpc.cancel(.terminalOutput)), as: UTF8.self)
        XCTAssertTrue(interrupt.contains("Interrupt"))
        XCTAssertFalse(interrupt.contains("terminal.close"))
        let interactive = try rpc.start(.terminalOutput, AttachTerminal(threadId: thread, terminalId: "one", cols: 60, rows: 20))
        XCTAssertFalse(String(decoding: interactive, as: UTF8.self).contains("cwd"))
        guard case .retired = try rpc.decode(Data(#"{"_tag":"Chunk","requestId":"1","values":[{}]}"#.utf8)) else { return XCTFail() }
        let command = try XCTUnwrap(CommandID("write"))
        let request = try WriteTerminal(thread: thread, id: "one", pid: 5, input: "你好\r")
        XCTAssertEqual(request.expectedPid, 5)
        _ = try rpc.start(.command(command), request)
        let success = Data(#"{"_tag":"Exit","requestId":"3","exit":{"_tag":"Success"}}"#.utf8)
        guard case .reply(_, .auxiliary(let result)) = try rpc.decode(success) else { return XCTFail() }
        XCTAssertTrue(result is EmptyResult)
        XCTAssertThrowsError(try WriteTerminal(thread: thread, id: "one", pid: 1, input: ""))
        XCTAssertThrowsError(try WriteTerminal(thread: thread, id: "one", pid: 0, input: "x"))
        XCTAssertThrowsError(try WriteTerminal(thread: thread, id: "one", pid: 5, input: String(repeating: "😀", count: 32769)))
    }

    func testStreamIsolationAndPermissionFailures() throws {
        let thread = try XCTUnwrap(ThreadID("t"))
        var list: [TerminalItem] = []
        let change: TerminalMetadata = try decode(#"""
        {"type":"snapshot","terminals":[{"threadId":"other","terminalId":"one","label":"","cwd":"/other","status":"running"},
        {"threadId":"t","terminalId":"one","label":"","cwd":"/repo","status":"running"}]}
        """#)
        try change.apply(to: &list, thread: thread)
        XCTAssertEqual(list.map(\.cwd), ["/repo"])
        let remove: TerminalMetadata = try decode(#"{"type":"remove","threadId":"other","terminalId":"one"}"#)
        try remove.apply(to: &list, thread: thread)
        XCTAssertEqual(list.count, 1)
        var rpc = RPCSubscriptions()
        _ = try rpc.start(.terminalList, TerminalList())
        _ = try rpc.start(.terminalOutput, AttachTerminal(threadId: thread, terminalId: "one", cols: 50, rows: 24))
        let id = try XCTUnwrap(CommandID("open"))
        _ = try rpc.start(.command(id), PreviewOpen(threadId: thread, url: try profile().baseURL))
        func denied(_ id: Int, _ permission: String) throws -> RPCFrame {
            let value = #"""
            {"_tag":"Exit","requestId":"\#(id)","exit":{"_tag":"Failure","cause":[{"error":{"_tag":"EnvironmentAuthorizationError",
            "requiredScope":"orchestration:operate","requiredPermission":"\#(permission)"}}]}}
            """#
            return try rpc.decode(Data(value.utf8))
        }
        guard case .exit(.terminalList, .terminalReadDenied) = try denied(1, "terminal:read"),
              case .exit(.terminalOutput, .terminalOperateDenied) = try denied(2, "terminal:operate"),
              case .receipt(_, .failure(.previewDenied)) = try denied(3, "preview:operate") else { return XCTFail() }
        let malformed = Data(#"{"_tag":"Chunk","requestId":"2","values":[false]}"#.utf8)
        guard case .exit(.terminalOutput, .invalidResponse) = try rpc.decode(malformed) else { return XCTFail() }
    }

    func testTerminalSnapshotsDuplicateOutputAndReplacement() throws {
        let target = try target(profile())
        let (_, sink) = TerminalWatch.Updates.makeStream()
        let watch = TerminalWatch(target: target, preferred: nil, sink: sink)
        watch.items = [try decode(#"{"threadId":"t","terminalId":"one","label":"","cwd":"/repo","status":"running","pid":5}"#)]
        watch.select("one", interacting: true)
        let snapshot: TerminalEvent = try decode(#"""
        {"type":"snapshot","snapshot":{"threadId":"t","terminalId":"one","cwd":"/repo","status":"running","pid":5,
          "supportsConditionalWrites":true,"history":"first","sequence":10,"cols":65,"rows":22}}
        """#)
        try watch.apply(snapshot)
        let first = try XCTUnwrap(watch.process)
        let output: TerminalEvent = try decode(#"{"type":"output","threadId":"t","terminalId":"one","data":"!","sequence":11}"#)
        try watch.apply(output)
        try watch.apply(output)
        XCTAssertEqual(watch.screen.text.string, "first!")
        XCTAssertEqual(watch.screen.grid, TerminalGrid(cols: 65, rows: 22))
        XCTAssertThrowsError(try watch.apply(decode(#"{"type":"output","threadId":"t","terminalId":"one","data":"x","sequence":13}"#)))
        XCTAssertThrowsError(try watch.apply(decode(#"{"type":"cleared","threadId":"other","terminalId":"one"}"#)))
        try watch.apply(snapshot)
        XCTAssertNotEqual(first, watch.process)
        XCTAssertEqual(watch.screen.text.string, "first")
        try watch.apply(decode(#"{"type":"exited","threadId":"t","terminalId":"one","sequence":11,"exitCode":0}"#))
        XCTAssertNil(watch.process)
        watch.select("one", interacting: false)
        try watch.apply(snapshot)
        XCTAssertNil(watch.process)
        watch.select("one", interacting: true)
        XCTAssertThrowsError(try watch.apply(decode(#"""
        {"type":"snapshot","snapshot":{"threadId":"t","terminalId":"one","cwd":"/repo","status":"running","pid":5,
          "history":"","sequence":1}}
        """#))) { XCTAssertEqual($0 as? T3Error, .terminalUnsupported) }
        XCTAssertThrowsError(try watch.apply(decode(#"""
        {"type":"snapshot","snapshot":{"threadId":"t","terminalId":"one","cwd":"/repo","status":"running","pid":6,
          "supportsConditionalWrites":true,"history":"","sequence":1}}
        """#)))
        XCTAssertNil(watch.process)
    }

    func testFirstInteractiveSnapshotCannotInheritReplacedProcess() throws {
        let (_, sink) = TerminalWatch.Updates.makeStream()
        let watch = TerminalWatch(target: try target(profile()), preferred: nil, sink: sink)
        let original = #"{"threadId":"t","terminalId":"one","label":"","cwd":"/repo","status":"running","pid":5,"worktreePath":"/tree"}"#
        for replacement in [original.replacingOccurrences(of: "5", with: "6"),
                            original.replacingOccurrences(of: "/repo", with: "/new"),
                            original.replacingOccurrences(of: "/tree", with: "/new")] {
            watch.items = [try decode(original)]
            watch.select("one", interacting: true)
            XCTAssertTrue(watch.selectionValid)
            watch.items = [try decode(replacement)]
            XCTAssertFalse(watch.selectionValid)
            let body = replacement.dropLast() + #", "history":"", "sequence":1,"supportsConditionalWrites":true}"#
            let event: TerminalEvent = try decode(#"{"type":"snapshot","snapshot":\#(body)}"#)
            XCTAssertThrowsError(try watch.apply(event)) { XCTAssertEqual($0 as? T3Error, .terminalChanged) }
            XCTAssertNil(watch.process)
        }
    }

    func testANSIChunksWideCharactersAndScrollbackBounds() throws {
        var screen = TerminalBuffer()
        screen.append("0%\r50%\r100%\u{1b}[")
        screen.append("K\r\n\u{1b}[32m中文\u{1b}[0m\u{1b}]52;ignored")
        screen.append("\u{1b}\\ok\u{8}!\r\n")
        let text = screen.text
        XCTAssertEqual(text.string, "100%\n中文o!\n")
        XCTAssertEqual(text.colors.first?.index, 2)
        XCTAssertEqual(text.colors.first?.range, NSRange(location: 5, length: 2))
        screen.append("\u{1b}[2J\u{1b}[H新\u{1b}[?1049h")
        XCTAssertEqual(screen.text.string, "新")
        XCTAssertTrue(screen.text.simplified)
        screen.append(String(repeating: "\n", count: 1300))
        XCTAssertTrue(screen.text.truncated)
        XCTAssertLessThanOrEqual(screen.text.string.count, 1200)
        var wrapped = TerminalBuffer(grid: TerminalGrid(cols: 4, rows: 3))
        wrapped.append("中ab好")
        XCTAssertEqual(wrapped.text.string, "中ab\n好")
        XCTAssertEqual(TerminalGrid(cols: 0, rows: 900), TerminalGrid(cols: 1, rows: 500))
    }

    func testDirectPreviewEffectivePortAndOrigin() throws {
        let host = try profile()
        let page = try PreviewSite(profile: host, server: false, secure: true, port: "443", path: "文档/预览")
        XCTAssertEqual(page.origin, "https://studio.example")
        XCTAssertEqual(page.url.path, "/文档/预览")
        XCTAssertTrue(page.allows(URL(string: "https://STUDIO.example:443/one")))
        for path in ["http://studio.example/", "https://studio.example:8443/", "https://studio.example.evil/",
                     "https://evil@studio.example/", "javascript:alert(1)", "file:///tmp/test", "about:blank"] {
            XCTAssertFalse(page.allows(URL(string: path)))
        }
        let rules = try page.contentRules
        XCTAssertFalse(rules.contains("文档") || rules.contains("team"))
        XCTAssertTrue(rules.contains("ignore-previous-rules"))
        for port in ["", "0", "-1", "65536", "8000", "80@host", "80/../"] {
            XCTAssertThrowsError(try PreviewSite(profile: host, server: false, secure: false, port: port, path: "/"))
        }
        for path in ["//other", "/..", "/%2Fother", "/\\other", "/?query", "/#fragment"] {
            XCTAssertThrowsError(try PreviewSite(profile: host, server: true, secure: false, port: "3000", path: path))
        }
        let loopback = try profile(base: "http://127.0.0.1:9000")
        XCTAssertThrowsError(try PreviewSite(profile: loopback, server: false, secure: false, port: "3000", path: "/"))
        XCTAssertEqual(try PreviewSite(profile: loopback, server: true, secure: false, port: "3000", path: "/").url.host, "localhost")
    }

    func testMediaTicketIsolationAndExpiry() throws {
        let host = try profile()
        let target = try target(host)
        let tab = PreviewTab(id: "tab+1", origin: "http://localhost:3000", failed: false, target: target)
        let site = try PreviewSite(profile: host, server: true, secure: false, port: "3000", path: "/demo")
        let request = PreviewOpen(threadId: target.scope.threadId, url: site.url)
        XCTAssertEqual(request.profileId, "incognito")
        XCTAssertEqual(request.runtime, "server")
        XCTAssertFalse(request.reveal)
        let grant = try grant(host)
        let now = Date()
        let ticket = SocketTicket(ticket: UUID().uuidString, expiresAt: ISO8601DateFormatter().string(from: now.addingTimeInterval(60)))
        let media = try PreviewUpgrade(ticket: ticket, grant: grant, tab: tab, now: now)
        XCTAssertEqual(media.url.scheme, "wss")
        XCTAssertEqual(media.url.host, "studio.example")
        XCTAssertEqual(media.url.port, 8000)
        XCTAssertEqual(media.url.path, "/team/api/preview-stream/ws")
        XCTAssertTrue(media.url.absoluteString.contains("tab%2B1"))
        XCTAssertTrue(media.url.absoluteString.contains("interactive=false"))
        XCTAssertFalse(media.url.absoluteString.contains(grant.token))
        XCTAssertFalse(String(reflecting: media).contains(ticket.ticket))
        XCTAssertThrowsError(try PreviewUpgrade(ticket: ticket, grant: grant, tab: tab, now: now.addingTimeInterval(90)))
        XCTAssertThrowsError(try PreviewUpgrade(ticket: ticket, grant: self.grant(profile()), tab: tab, now: now))
        XCTAssertEqual(try Endpoint.mediaTicket.url(on: host.baseURL).path, "/team/api/auth/websocket-ticket/media")
    }

    func testDesktopNavigationOrderOriginAndTabBinding() throws {
        let host = try profile()
        let target = try target(host)
        let snapshot: PreviewSnapshot = try decode(#"""
        {"threadId":"t","tabId":"one","runtime":"server","navStatus":{"_tag":"Success","url":"http://localhost:3000/demo?x=1"}}
        """#)
        let tab = try snapshot.tab(for: target, profile: host)
        XCTAssertEqual(tab.origin, "http://localhost:3000")
        var nav = PreviewNavigation(tab: tab, epoch: "server", revision: 5)
        func event(_ revision: UInt64, tab: String = "one", epoch: String = "server", type: String = "closed") -> PreviewEvent {
            PreviewEvent(type: type, threadId: target.scope.threadId, tabId: tab, serverEpoch: epoch, revision: revision, snapshot: nil)
        }
        XCTAssertNoThrow(try nav.apply(event(4), profile: host))
        XCTAssertNoThrow(try nav.apply(event(7, tab: "other"), profile: host))
        XCTAssertThrowsError(try nav.apply(event(1, epoch: "restart"), profile: host))
        let external: PreviewEvent = try decode(#"""
        {"threadId":"t","tabId":"one","serverEpoch":"server","revision":6,"type":"navigated",
         "snapshot":{"threadId":"t","tabId":"one","runtime":"server","navStatus":{"_tag":"Loading","url":"https://other.example/"}}}
        """#)
        XCTAssertThrowsError(try nav.apply(external, profile: host)) { XCTAssertEqual($0 as? T3Error, .previewOrigin) }
        XCTAssertThrowsError(try nav.apply(event(7), profile: host)) { XCTAssertEqual($0 as? T3Error, .previewGone) }
        XCTAssertThrowsError(try nav.apply(event(8, type: "failed"), profile: host)) { XCTAssertEqual($0 as? T3Error, .previewLoad) }
        XCTAssertThrowsError(try T3ClientCore.PreviewMessage(type: "hostSetup").check()) { XCTAssertEqual($0 as? T3Error, .previewSetup) }
        XCTAssertThrowsError(try T3ClientCore.PreviewMessage(type: "unavailable").check()) { XCTAssertEqual($0 as? T3Error, .previewUnavailable) }
    }
}
