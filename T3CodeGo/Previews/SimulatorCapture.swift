#if DEBUG && targetEnvironment(simulator)
import AgentAppCore
import Foundation
import UIKit
@testable import T3ClientCore

/// 只供模拟器截图。独立临时目录、合成投影、无外部传输，也不启动工作区监听。
enum SimulatorCapture: String {
    case pairing, connected, offline, conversation, typography, media, attention, sidebar, threadLinks, notifications, review, tools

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
        let chat = self == .conversation || self == .typography || self == .media || self == .review || self == .tools
        let projects: String
        switch self {
        case .attention: projects = Self.attentionShell
        case .sidebar: projects = Self.sidebarShell
        case .threadLinks: projects = Self.linkShell
        case .notifications: projects = Self.notificationShell
        case .review, .tools: projects = ReviewSample.shell
        default: projects = chat ? Self.chatShell : Self.shell
        }
        let shell = try JSONDecoder().decode(ShellSnapshot.self, from: Data(projects.utf8))
        let source: String
        switch self {
        case .conversation, .review, .tools: source = Self.conversationThread
        case .media: source = Self.mediaThread
        case .attention: source = Self.stages
        case .sidebar: source = Self.thinking
        case .threadLinks: source = Self.linkParent
        case .notifications: source = Self.empty
        case .typography: source = Self.typographyThread
        default: source = Self.thread
        }
        let snapshot = try JSONDecoder().decode(ThreadBoundedSnapshot.self, from: Data(source.utf8))
        var timeline = ThreadTimeline(snapshot: snapshot)
        try timeline.apply(.synchronized)
        let scope = DeliveryScope(profile: profile, threadId: timeline.threadId)
        if self == .offline {
            _ = try await delivery.enqueue(MessageDraft(version: 1, text: "请保留已有的阅读位置。"), in: scope)
        }
        if self == .conversation {
            let file = MessageDispatch.Attachment(type: .image, id: "draft", name: "草稿.png", mimeType: "image/png", sizeBytes: 512)
            try await delivery.save(MessageDraft(version: 2, text: "", attachments: [file]), in: scope)
        } else if !chat && self != .attention && self != .sidebar {
            try await delivery.save(MessageDraft(version: 2, text: "再检查一下空列表的情况。"), in: scope)
        }
        var access = SessionAccess(canOperate: true, kind: .dpop, canReadFiles: self != .threadLinks)
        access.canWriteGit = self == .review
        access.canReadTerminal = self == .tools
        access.canOperateTerminal = self == .tools
        access.canOperatePreview = self == .tools
        access.serverBrowser = self == .tools
        access.uploads = UploadLimits(images: true, files: 52_428_800, questions: true)
        let models = try JSONDecoder().decode(ModelCatalog.self, from: Data(Self.catalog.utf8))
        let update = LiveUpdate(phase: self == .offline ? .reconnecting : .synchronized,
                                access: self == .offline ? nil : access,
                                shell: shell, timeline: timeline, loadingHistory: false, historyIssue: nil)
        var alternateShell = shell
        let others: [String]
        switch self {
        case .sidebar:
            // 切入下一个样例时带回新投影，模拟原会话结束且桌面已读。
            try alternateShell.apply(JSONDecoder().decode(ShellChange.self, from: Data(Self.sidebarCompletion.utf8)))
            others = [Self.finishedThread]
        case .attention: others = [Self.runningStage, Self.finishedThread]
        case .threadLinks: others = [Self.linkChild]
        case .notifications: others = [Self.thread]
        case .review, .tools: others = []
        default: others = [chat ? Self.thinking : Self.empty]
        }
        let alternatives = try others.map { json -> LiveUpdate in
            var other = ThreadTimeline(snapshot: try JSONDecoder().decode(ThreadBoundedSnapshot.self, from: Data(json.utf8)))
            try other.apply(.synchronized)
            return LiveUpdate(phase: .synchronized, access: access, shell: alternateShell, timeline: other,
                              loadingHistory: false, historyIssue: nil)
        }
        store.showCapture(profile, update: update, models: models, alternatives: alternatives)
        if self == .notifications {
            // 模拟冷启动时先收到通知点击，随后才创建根视图。只打开会话，不授权、不发命令。
            WorkspaceNotifications.shared.route(profile.id.uuidString, "t", decision: nil)
        }
        return (check, store)
    }

    static func photoReceipt(_ info: AttachmentUpload, number: Int) -> MessageDispatch.Attachment {
        MessageDispatch.Attachment(type: info.type, id: "picked-\(number)", name: info.name,
                                   mimeType: info.mimeType, sizeBytes: info.sizeBytes)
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

    // 只替换隔离场景中的下载结果，解码、缓存、缩略图和全屏操作走聊天页原有路径。
    @MainActor
    static func document(_ source: ChatFileSource) throws -> URL {
        guard case .computer("D:/demo files/画册 (2).pdf") = source else { throw T3Error.fileUnavailable }
        let page = CGRect(x: 0, y: 0, width: 480, height: 360)
        let pdf = UIGraphicsPDFRenderer(bounds: page).pdfData { renderer in
            renderer.beginPage()
            let heading: NSString = "山景画册 · 导出说明"
            heading.draw(at: CGPoint(x: 32, y: 36), withAttributes: [.font: UIFont.systemFont(ofSize: 25, weight: .semibold)])
            let note: NSString = "横幅与方图已导出，可存储到文件。"
            note.draw(at: CGPoint(x: 32, y: 90), withAttributes: [.font: UIFont.systemFont(ofSize: 16)])
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try pdf.write(to: url)
        return url
    }

    @MainActor
    static func image(_ source: ChatImageSource) throws -> Data {
        let color: UIColor
        var width: CGFloat = 160
        switch source {
        case .attachment("draft"): color = .systemOrange
        case .attachment("input"): color = .systemTeal
        case .attachment("output"), .attachment("second"): color = .systemIndigo
        case .file("D:/demo files/山景 (2).png"):
            width = 640
            color = .systemBlue
        case .file("导出/晚霞 (3).png"), .file("D:/demo files/晚霞 (3).png"):
            width = 960
            color = .systemOrange
        default: throw T3Error.attachmentUnsupported
        }
        let size = CGSize(width: width, height: 160)
        return UIGraphicsImageRenderer(size: size).pngData { context in
            color.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            UIColor.systemYellow.setFill()
            UIBezierPath(ovalIn: CGRect(x: width * 0.7, y: 24, width: 30, height: 30)).fill()
            let ridge = UIBezierPath()
            ridge.move(to: CGPoint(x: 0, y: 123))
            ridge.addLine(to: CGPoint(x: width * 0.33, y: 44))
            ridge.addLine(to: CGPoint(x: width * 0.72, y: 120))
            ridge.addLine(to: CGPoint(x: width, y: 72))
            ridge.addLine(to: CGPoint(x: width, y: 160))
            ridge.addLine(to: CGPoint(x: 0, y: 160))
            UIColor.white.withAlphaComponent(0.68).setFill()
            ridge.fill()
        }
    }

    private static let chatShell = #"""
    {"snapshotSequence":20,"projects":[{"id":"p","title":"图像工作室","workspaceRoot":"/workspace/Studio"}],
     "threads":[
        {"id":"t","projectId":"p","title":"山景插画","status":"idle","updatedAt":"2026-08-01T07:30:00Z",
         "runtimeMode":"approval-required","interactionMode":"default","modelSelection":{"instanceId":"local","model":"studio-code"}},
        {"id":"old","projectId":"p","title":"绘制草图","status":"idle","updatedAt":"2026-08-01T07:20:00Z"},
        {"id":"latest","projectId":"p","title":"查看导出尺寸","status":"completed","updatedAt":"2026-08-01T07:45:00Z"},
        {"id":"t2","projectId":"p","title":"整理色板","status":"running","activeRunId":"r2","updatedAt":"2026-08-01T07:10:00Z",
         "runtimeMode":"approval-required","interactionMode":"default","modelSelection":{"instanceId":"local","model":"studio-code"}}],
     "archivedThreads":[]}
    """#

    private static let sidebarShell = #"""
    {"snapshotSequence":28,"projects":[
       {"id":"empty","title":"印刷素材","workspaceRoot":"/workspace/Assets"},
       {"id":"archive","title":"出版设计","workspaceRoot":"/workspace/Print"},
       {"id":"p","title":"图像工作室","workspaceRoot":"/workspace/Studio"}],
     "threads":[
       {"id":"book","projectId":"archive","title":"校对画册目录","status":"completed","latestRunId":"book-run",
        "latestRunCompletedAt":"2026-12-31T07:35:00Z","updatedAt":"2026-12-31T07:35:00Z"},
       {"id":"t2","projectId":"p","title":"整理色板","status":"running","activeRunId":"r2",
        "activityRunStartedAt":"2026-12-31T07:10:00Z","lastVisitedAt":"2026-12-31T07:31:00Z",
        "updatedAt":"2026-12-31T07:31:00Z","runtimeMode":"approval-required","interactionMode":"default",
        "modelSelection":{"instanceId":"local","model":"studio-code"}}],"archivedThreads":[]}
    """#

    private static let sidebarCompletion = #"""
    {"kind":"thread.updated","sequence":29,"location":"active","thread":{
      "id":"t2","projectId":"p","title":"整理色板","status":"completed","latestRunId":"r2",
      "latestRunCompletedAt":"2026-12-31T07:32:00Z","lastVisitedAt":"2026-12-31T07:34:00Z","updatedAt":"2026-12-31T07:32:00Z"}}
    """#

    private static let attentionShell = #"""
    {"snapshotSequence":28,"projects":[{"id":"p","title":"图像工作室","workspaceRoot":"/workspace/Studio"},
      {"id":"archive","title":"出版设计","workspaceRoot":"/workspace/Print"}],
     "threads":[
       {"id":"t","projectId":"p","title":"山景插画","status":"completed","latestRunId":"r","updatedAt":"2026-12-31T07:30:00Z",
        "runtimeMode":"approval-required","interactionMode":"default","modelSelection":{"instanceId":"local","model":"studio-code"}},
       {"id":"book","projectId":"archive","title":"校对画册目录","status":"completed","latestRunId":"book-run",
        "latestRunCompletedAt":"2026-12-31T07:35:00Z","updatedAt":"2026-12-31T07:35:00Z"},
       {"id":"t2","projectId":"p","title":"整理色板","status":"running","activeRunId":"r2","updatedAt":"2026-12-31T07:10:00Z",
        "runtimeMode":"approval-required","interactionMode":"default","modelSelection":{"instanceId":"local","model":"studio-code"}}],
     "archivedThreads":[]}
    """#

    private static let stages = #"""
    {"snapshotSequence":24,"historyCursor":null,"hasMoreHistory":false,"latestLocalTurnOrdinal":6,
     "projection":{"thread":{"id":"t","projectId":"p","title":"山景插画"},"messages":[],
       "runs":[{"id":"r","threadId":"t","ordinal":1,"status":"completed","userMessageId":"m"}],
       "visibleTurnItems":[
        {"position":0,"visibility":"local","sourceThreadId":"t","sourceItemId":"u",
         "item":{"id":"u","threadId":"t","runId":"r","type":"user_message","messageId":"m","text":"给这组插画配一套春季色板。"}},
        {"position":1,"visibility":"local","sourceThreadId":"t","sourceItemId":"one",
         "item":{"id":"one","threadId":"t","runId":"r","type":"assistant_message","messageId":"a","phase":"commentary",
           "text":"我先提取天空和山脊的主色。","updatedAt":"2026-12-31T07:28:00Z"}},
        {"position":2,"visibility":"local","sourceThreadId":"t","sourceItemId":"two",
         "item":{"id":"two","threadId":"t","runId":"r","type":"assistant_message","messageId":"b","phase":"partial_answer",
           "text":"主色已经选好，正在核对文字对比度。","updatedAt":"2026-12-31T07:29:00Z"}},
        {"position":3,"visibility":"local","sourceThreadId":"t","sourceItemId":"read1",
         "item":{"id":"read1","threadId":"t","runId":"r","type":"dynamic_tool","toolName":"Read","status":"completed",
           "viewedImagePath":"/D:/demo files/山景 (2).png"}},
        {"position":4,"visibility":"local","sourceThreadId":"t","sourceItemId":"read2",
         "item":{"id":"read2","threadId":"t","runId":"r","type":"dynamic_tool","toolName":"Read","status":"completed",
           "viewedImagePath":"D:\\demo files\\晚霞 (3).png"}},
        {"position":5,"visibility":"local","sourceThreadId":"t","sourceItemId":"three",
         "item":{"id":"three","threadId":"t","runId":"r","type":"assistant_message","messageId":"c","phase":"final_answer",
           "text":"**春季色板已完成。** 天空用浅青色，山脊用松绿色，标题用墨蓝色。","updatedAt":"2026-12-31T07:30:00Z"}}]}}
    """#

    private static let runningStage = #"""
    {"snapshotSequence":25,"historyCursor":null,"hasMoreHistory":false,"latestLocalTurnOrdinal":5,
     "projection":{"thread":{"id":"t2","projectId":"p","title":"整理色板"},
       "runs":[{"id":"r2","threadId":"t2","ordinal":1,"status":"running","userMessageId":"m2"},
               {"id":"next","threadId":"t2","ordinal":2,"status":"queued","queuePosition":1,"userMessageId":"q"}],
       "messages":[{"id":"q","threadId":"t2","role":"user","runId":"next","text":"再补充一版深色背景。","streaming":false,
                    "attachments":[{"id":"input","type":"image","mimeType":"image/png","name":"背景.png"}]}],
       "visibleTurnItems":[
        {"position":0,"visibility":"local","sourceThreadId":"t2","sourceItemId":"u",
         "item":{"id":"u","threadId":"t2","runId":"r2","type":"user_message","messageId":"m2","text":"整理一下印刷用色。"}},
        {"position":1,"visibility":"local","sourceThreadId":"t2","sourceItemId":"a",
         "item":{"id":"a","threadId":"t2","runId":"r2","type":"assistant_message","messageId":"a2",
          "text":"已找到三组颜色，正在检查印刷效果。","updatedAt":"2026-12-31T07:10:00Z"}},
        {"position":2,"visibility":"local","sourceThreadId":"t2","sourceItemId":"first",
         "item":{"id":"first","threadId":"t2","runId":"r2","type":"command_execution","description":"检查印刷配置","status":"failed","exitCode":1}},
        {"position":3,"visibility":"local","sourceThreadId":"t2","sourceItemId":"queued",
         "item":{"id":"queued","threadId":"t2","runId":"next","type":"user_message","messageId":"q","inputIntent":"queued_turn","text":"再补充一版深色背景。"}},
        {"position":4,"visibility":"local","sourceThreadId":"t2","sourceItemId":"second",
         "item":{"id":"second","threadId":"t2","runId":"r2","type":"dynamic_tool","toolName":"核对色板","status":"running"}}]}}
    """#

    private static let finishedThread = #"""
    {"snapshotSequence":26,"historyCursor":null,"hasMoreHistory":false,"latestLocalTurnOrdinal":1,
     "projection":{"thread":{"id":"book","projectId":"archive","title":"校对画册目录"},"visibleTurnItems":[],
       "messages":[{"id":"book-answer","threadId":"book","role":"assistant","runId":"book-run",
         "text":"目录与正文页码一致。","updatedAt":"2026-12-31T07:35:00Z","streaming":false}]}}
    """#

    private static let mediaThread = #"""
    {"snapshotSequence":20,"historyCursor":null,"hasMoreHistory":false,"latestLocalTurnOrdinal":2,
     "projection":{"thread":{"id":"t","projectId":"p","title":"山景插画"},"visibleTurnItems":[],
      "messages":[{"id":"u","threadId":"t","role":"user","text":"将这两张图排成横幅，并导出画册。","streaming":false,
          "attachments":[{"type":"image","id":"input","name":"山景.png","mimeType":"image/png"},
                         {"type":"image","id":"second","name":"暮色.png","mimeType":"image/png"}]},
        {"id":"a","threadId":"t","role":"assistant","updatedAt":"2026-08-01T07:30:00Z","streaming":false,
          "text":"@file:\"D:/demo files/画册 (2).pdf\"\n\n![山脊](/D:/demo%20files/山景%20(2).png)\n\n![晚霞](导出/晚霞 (3).png)"}]}}
    """#

    private static let conversationThread = #"""
    {"snapshotSequence":20,"historyCursor":null,"hasMoreHistory":false,"latestLocalTurnOrdinal":5,
     "projection":{"thread":{"id":"t","projectId":"p","title":"山景插画"},"messages":[],
      "runs":[{"id":"r","threadId":"t","ordinal":1,"status":"completed","userMessageId":"m"}],
      "visibleTurnItems":[
        {"position":0,"visibility":"local","sourceThreadId":"t","sourceItemId":"u",
         "item":{"id":"u","threadId":"t","runId":"r","type":"user_message","messageId":"m","text":"把山景改成横幅，再导出方图。",
          "attachments":[{"type":"image","id":"input","name":"山景.png","mimeType":"image/png"}]}},
        {"position":1,"visibility":"local","sourceThreadId":"t","sourceItemId":"think",
         "item":{"id":"think","threadId":"t","runId":"r","type":"reasoning","startedAt":"2026-08-01T07:30:01Z",
          "status":"completed","text":"保留山脊的轮廓，向两侧延伸天空。\n方图突出前景和太阳。"}},
        {"position":2,"visibility":"local","sourceThreadId":"t","sourceItemId":"tool",
         "item":{"id":"tool","threadId":"t","runId":"r","type":"command_execution","input":"render --panorama",
          "completedAt":"2026-08-01T07:30:06Z","status":"completed"}},
        {"position":3,"visibility":"local","sourceThreadId":"t","sourceItemId":"reply",
         "item":{"id":"reply","threadId":"t","runId":"r","type":"assistant_message","messageId":"a",
          "completedAt":"2026-08-01T07:30:07Z","text":"**横幅** 已导出。\n\n![山景横幅](/D:/demo%20files/山景 (2).png)",
          "attachments":[{"type":"image","id":"output","name":"方图.png","mimeType":"image/png"}]}},
        {"position":4,"visibility":"local","sourceThreadId":"t","sourceItemId":"checkpoint",
         "item":{"id":"checkpoint","threadId":"t","type":"checkpoint","title":"检查点"}}]}}
    """#

    private static let thinking = #"""
    {"snapshotSequence":21,"historyCursor":null,"hasMoreHistory":false,"latestLocalTurnOrdinal":1,
     "projection":{"thread":{"id":"t2","projectId":"p","title":"整理色板"},
      "runs":[{"id":"r2","threadId":"t2","ordinal":1,"status":"running","userMessageId":"m2"}],
      "messages":[{"id":"m2","threadId":"t2","role":"user","runId":"r2","text":"帮我整理一份春季色板。","streaming":false}],
      "visibleTurnItems":[]}}
    """#

    private static let typographyThread = #"""
    {"snapshotSequence":22,"historyCursor":null,"hasMoreHistory":false,"latestLocalTurnOrdinal":2,
     "projection":{"thread":{"id":"t","projectId":"p","title":"山景插画"},"visibleTurnItems":[],
      "messages":[{"id":"u","threadId":"t","role":"user","text":"说明这组插画的导出参数。","streaming":false},
        {"id":"a","threadId":"t","role":"assistant","updatedAt":"2026-08-01T07:34:00Z","streaming":false,
         "text":"### 画布与导出\n\n1. **横幅尺寸**\n   - 使用 `renderPanorama(width: 1920, height: 480)`，固定山脊的高度，保持**浅色区域**留白。\n   - **颜色配置**：`display_p3` 与 `sRGB` 各导出一份。\n2. **方图预览**\n   - 输出到 `previews/landscape_thumbnail_blue_sky_v2.png`，缩略图宽度为 **320 点**。\n   - 运行 `export --preset square --scale 2`，再核对 [导出说明](/D:/demo/notes.md)。\n\n> 建议先看缩略图，再检查原图的边缘。"}]}}
    """#

    private static let empty = #"""
    {"snapshotSequence":20,"historyCursor":null,"hasMoreHistory":false,"latestLocalTurnOrdinal":0,
     "projection":{"thread":{"id":"t2","projectId":"p","title":"适配深色模式"},
       "runs":[],"messages":[],"runtimeRequests":[],"turnItems":[],"visibleTurnItems":[]}}
    """#

    private static let catalog = #"""
    {"providers":[{"instanceId":"local","displayName":"开发环境","enabled":true,"installed":true,
      "supportedRuntimeModes":["approval-required","auto-accept-edits","auto","full-access"],
      "showInteractionModeToggle":true,"slashCommands":[{"name":"review","description":"审查当前改动"}],
      "models":[{"slug":"studio-code","name":"Studio Code","isDefault":true,"capabilities":{"optionDescriptors":[
        {"id":"reasoningEffort","role":"reasoning","label":"推理强度","type":"select","currentValue":"medium",
         "options":[{"id":"low","label":"低"},{"id":"medium","label":"中"},{"id":"high","label":"高"}]}]}},
        {"slug":"studio-mini","name":"Studio Mini"}]}]}
    """#

    private static let linkShell = #"""
    {"snapshotSequence":20,"projects":[{"id":"p","title":"阅读器","workspaceRoot":"/workspace/Reader"}],
     "threads":[{"id":"t","projectId":"p","title":"检查目录","status":"idle","updatedAt":"2026-12-29T00:00:00Z"},
      {"id":"thread:delegated-task:sample%3Aone","projectId":"p","title":"检查页码","status":"completed","creationSource":"mcp",
       "lineage":{"parentThreadId":"t","relationshipToParent":"subagent"},"updatedAt":"2026-12-29T00:00:01Z"}],
     "archivedThreads":[]}
    """#

    private static let linkParent = #"""
    {"snapshotSequence":5,"historyCursor":null,"hasMoreHistory":false,"latestLocalTurnOrdinal":1,
     "projection":{"thread":{"id":"t","projectId":"p","title":"检查目录"},"visibleTurnItems":[],
      "messages":[{"id":"link","threadId":"t","role":"assistant","streaming":false,
       "text":"[查看页码检查进度](t3-thread://v2/studio/thread:delegated-task:sample%3Aone)"}]}}
    """#

    private static let linkChild = #"""
    {"snapshotSequence":7,"historyCursor":null,"hasMoreHistory":false,"latestLocalTurnOrdinal":1,
     "projection":{"thread":{"id":"thread:delegated-task:sample%3Aone","projectId":"p","title":"检查页码"},"visibleTurnItems":[],
      "messages":[{"id":"answer","threadId":"thread:delegated-task:sample%3Aone","role":"assistant","streaming":false,
       "text":"目录页码已逐项核对。"}]}}
    """#

    private static let notificationShell = #"""
    {"snapshotSequence":20,"projects":[{"id":"p","title":"阅读器","workspaceRoot":"/workspace/Reader"}],
     "threads":[
        {"id":"t","projectId":"p","title":"修复列表滚动位置","status":"waiting","activeRunId":"r",
         "pendingRuntimeRequest":{"id":"check","kind":"command","createdAt":"2026-12-29T00:00:00Z"},"updatedAt":"2026-12-29T00:00:00Z"},
        {"id":"t2","projectId":"p","title":"适配深色模式","status":"idle","updatedAt":"2026-12-28T00:00:00Z"}],
     "archivedThreads":[]}
    """#

    private static let shell = #"""
    {"snapshotSequence":20,"projects":[
        {"id":"p","title":"阅读器","workspaceRoot":"/workspace/Reader"},
        {"id":"p2","title":"图标资源","workspaceRoot":"/workspace/Icons"}],
     "threads":[
        {"id":"t","projectId":"p","title":"修复列表滚动位置","status":"running","activeRunId":"r",
         "runtimeMode":"approval-required","interactionMode":"default","branch":"main","activeProviderThreadId":"fixture-provider",
         "modelSelection":{"instanceId":"local","model":"studio-code","options":[{"id":"reasoningEffort","value":"high"}]},"updatedAt":"2026-12-29T00:00:00Z"},
        {"id":"child","projectId":"p","title":"嵌套检查","status":"running","updatedAt":"2026-12-29T00:00:00Z",
         "lineage":{"parentThreadId":"t","relationshipToParent":"subagent"}},
        {"id":"t2","projectId":"p","title":"适配深色模式","status":"idle","updatedAt":"2026-12-28T00:00:00Z",
         "lineage":{"parentThreadId":"t","relationshipToParent":"fork"},"modelSelection":{"instanceId":"local","model":"studio-mini"}},
        {"id":"a1","projectId":"p","title":"代码块与表格","status":"idle","updatedAt":"2026-12-27T12:00:00Z"},
        {"id":"a2","projectId":"p","title":"优化加载性能","status":"idle","updatedAt":"2026-12-27T10:00:00Z"},
        {"id":"a3","projectId":"p","title":"检查导入文件","status":"idle","updatedAt":"2026-12-27T01:00:00Z"},
        {"id":"a4","projectId":"p","title":"改进阅读体验","status":"idle","updatedAt":"2026-12-27T00:00:00Z"},
        {"id":"a5","projectId":"p2","title":"添加启动图标","status":"idle","updatedAt":"2026-12-26T00:00:00Z"}],
     "archivedThreads":[{"id":"delegated","projectId":"p","title":"归档检查","status":"idle",
         "delegatedFrom":{"environmentId":"remote","threadId":"t"},"updatedAt":"2026-12-27T00:00:00Z"},
        {"id":"t3","projectId":"p","title":"初始化工程","status":"idle","updatedAt":"2026-12-27T00:00:00Z"}]}
    """#

    private static let thread = #"""
    {"snapshotSequence":18,"historyCursor":null,"hasMoreHistory":false,"latestLocalTurnOrdinal":4,
     "projection":{"thread":{"id":"t","projectId":"p","title":"修复列表滚动位置"},
      "providerThreads":[{"id":"fixture-provider","appThreadId":"t","contextUsage":{"usedTokens":16384,"maxTokens":131072,"toolUses":4}}],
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
