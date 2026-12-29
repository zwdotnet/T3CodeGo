#if DEBUG && targetEnvironment(simulator)
import AgentAppCore
import Foundation
@testable import T3ClientCore

/// 只供模拟器截图。独立临时目录、合成投影、无外部传输，也不启动工作区监听。
enum SimulatorCapture: String {
    case pairing, connected, offline

    static var requested: Self? {
        ProcessInfo.processInfo.environment["T3GO_CAPTURE_SCENE"].flatMap(Self.init(rawValue:))
    }

    static func sampleLink() -> String {
        "https://studio.example/pair#token=" + UUID().uuidString
    }

    @MainActor
    func makeWorkspace() async throws -> (StorageCheck, WorkspaceStore) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let database = try CacheStartup.open(at: root.appendingPathComponent("cache.sqlite3"))
        let delivery = DeliveryStore(file: root.appendingPathComponent("delivery.sqlite3"))
        let service = T3Service(transport: PreviewTransport(), proofs: DeviceProof())
        let store = WorkspaceStore(database: database, service: service, delivery: delivery, directory: root)
        let check = StorageCheck(database: database, defaults: .standard)
        if self == .pairing {
            store.showCapture(nil, update: nil)
            return (check, store)
        }
        let profile = ConnectionProfile(id: UUID(), baseURL: try PairingLink(Self.sampleLink()).baseURL,
                                        environmentId: "studio", label: "工作室电脑", serverVersion: "0.1.18",
                                        requestedAccess: .interactive)
        let shell = try JSONDecoder().decode(ShellSnapshot.self, from: Data(Self.shell.utf8))
        let snapshot = try JSONDecoder().decode(ThreadBoundedSnapshot.self, from: Data(Self.thread.utf8))
        var timeline = ThreadTimeline(snapshot: snapshot)
        try timeline.apply(.synchronized)
        let scope = DeliveryScope(profile: profile, threadId: timeline.threadId)
        if self == .offline {
            _ = try await delivery.enqueue(MessageDraft(version: 1, text: "请保留已有的阅读位置。"), in: scope)
        }
        try await delivery.save(MessageDraft(version: 2, text: "再检查一下空列表的情况。"), in: scope)
        let update = LiveUpdate(phase: self == .offline ? .reconnecting : .synchronized,
                                access: self == .offline ? nil : SessionAccess(canOperate: true, kind: .dpop),
                                shell: shell, timeline: timeline, loadingHistory: false, historyIssue: nil)
        store.showCapture(profile, update: update)
        return (check, store)
    }

    private struct PreviewTransport: HTTPTransport {
        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            guard let url = request.url, url.host == "studio.example", request.httpMethod == "GET",
                  let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)
            else { throw T3Error.network }
            let json: String
            switch url.path {
            case "/.well-known/t3/environment":
                json = #"""
                {"environmentId":"studio","label":"工作室电脑","serverVersion":"0.1.18",
                 "orchestrationProtocolVersion":2,"capabilities":{"accessTokenRenewal":true}}
                """#
            case "/api/auth/session":
                json = #"{"authenticated":false,"auth":{"sessionMethods":["dpop-access-token"]}}"#
            default: throw T3Error.network
            }
            return (Data(json.utf8), response)
        }
    }

    private static let shell = #"""
    {"snapshotSequence":20,"projects":[
        {"id":"p","title":"阅读器","workspaceRoot":"/workspace/Reader"},
        {"id":"p2","title":"图标资源","workspaceRoot":"/workspace/Icons"}],
     "threads":[
        {"id":"t","projectId":"p","title":"修复列表滚动位置","status":"running","activeRunId":"r",
         "modelSelection":{"model":"示例模型"},"updatedAt":"2026-12-29T00:00:00Z"},
        {"id":"t2","projectId":"p","title":"适配深色模式","status":"idle","updatedAt":"2026-12-28T00:00:00Z"}],
     "archivedThreads":[{"id":"t3","projectId":"p","title":"初始化工程","status":"idle","updatedAt":"2026-12-27T00:00:00Z"}]}
    """#

    private static let thread = #"""
    {"snapshotSequence":18,"historyCursor":null,"hasMoreHistory":false,"latestLocalTurnOrdinal":4,
     "projection":{"thread":{"id":"t","projectId":"p","title":"修复列表滚动位置"},
      "runs":[{"id":"r","threadId":"t","ordinal":1,"status":"running","userMessageId":"m"},
              {"id":"queued","threadId":"t","ordinal":2,"status":"queued","queuePosition":1,"userMessageId":"q"}],
      "messages":[{"id":"q","threadId":"t","role":"user","runId":"queued","text":"补充跨页滚动的回归用例。","streaming":false}],
      "runtimeRequests":[
         {"id":"check","nodeId":"n1","kind":"command","status":"pending","responseCapability":{"type":"live","providerSessionId":"demo"}},
         {"id":"ask","nodeId":"n2","kind":"user_input","status":"pending","responseCapability":{"type":"live","providerSessionId":"demo"}}],
      "turnItems":[
         {"id":"a","threadId":"t","nodeId":"n1","type":"approval_request","ordinal":5,
          "requestId":"check","requestKind":"command","prompt":"swift test --filter ReadingPositionTests",
          "reason":"验证上翻后能否恢复到原来的条目。",
          "options":[{"decision":"accept","label":"允许一次"},{"decision":"decline","label":"拒绝"}]},
         {"id":"b","threadId":"t","nodeId":"n2","type":"user_input_request","ordinal":6,"requestId":"ask",
          "questions":[{"id":"size","header":"分页大小","question":"下次上翻时读取多少条？","allowCustomAnswer":false,
            "options":[{"label":"40 条","value":"40"},{"label":"20 条","value":"20"}]}]}],
      "visibleTurnItems":[
         {"position":0,"visibility":"local","sourceThreadId":"t","sourceItemId":"u",
          "item":{"id":"u","type":"user_message","threadId":"t","messageId":"m","text":"向上翻页后，能否停留在原来的段落？"}},
         {"position":1,"visibility":"local","sourceThreadId":"t","sourceItemId":"c",
          "item":{"id":"c","type":"assistant_message","threadId":"t","messageId":"resp",
                  "text":"先记录可见条目的位置。\n\n```swift\nlet anchor = visible.first?.id\n```","streaming":false}},
         {"position":2,"visibility":"local","sourceThreadId":"t","sourceItemId":"tool",
          "item":{"id":"tool","type":"command_execution","threadId":"t","status":"running","input":"swift build"}},
         {"position":3,"visibility":"local","sourceThreadId":"t","sourceItemId":"live",
          "item":{"id":"live","type":"assistant_message","threadId":"t","messageId":"answer","text":"正在比对翻页前后的可见条目…","streaming":true}}]}}
    """#
}
#endif
