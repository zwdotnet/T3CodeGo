import AgentAppCore
import Combine
import Foundation
import T3ClientCore
import UserNotifications

/// 在宿主打开数据库之前接住通知点击。只有前台已同步的工作区可以消费一次。
@MainActor
final class WorkspaceNotifications: ObservableObject {
    struct Decision {
        let context: ApprovalNotificationContext
        let choice: String
    }

    struct Destination {
        let id = UUID()
        let connection: UUID
        let thread: ThreadID
        let decision: Decision?
    }

    static let shared = WorkspaceNotifications()
    private let manager = NotificationActionManager.shared
    private let preference = "t3codego.backgroundNotifications.v1"
    private var lookups: [ThreadID: Task<Void, Never>] = [:]
    @Published private(set) var destination: Destination?
    @Published private(set) var enabled: Bool
    @Published private(set) var requesting = false
    @Published private(set) var denied = false

    private init() {
        enabled = UserDefaults.standard.bool(forKey: preference)
    }

    func configure() {
        manager.configure(isDemoMode: false, openForApproval: true)
        manager.onApprovalAction = { [weak self] context, choice in
            guard self?.enabled == true else { return }
            self?.route(context.serverId, context.sessionId, decision: Decision(context: context, choice: choice))
        }
        manager.onOpenSession = { [weak self] server, thread in
            guard self?.enabled == true else { return }
            self?.route(server, thread, decision: nil)
        }
    }

    func route(_ server: String?, _ thread: String, decision: Decision?) {
        guard let server, let connection = UUID(uuidString: server), let id = ThreadID(thread) else { return }
        destination = Destination(connection: connection, thread: id, decision: decision)
    }

    func takeDestination() -> Destination? {
        defer { destination = nil }
        return destination
    }

    func setEnabled(_ value: Bool) async {
        guard !requesting else { return }
        requesting = true
        defer { requesting = false }
        let granted = value ? await manager.requestAuthorizationIfNeeded() : false
        denied = value && !granted
        enabled = granted
        UserDefaults.standard.set(granted, forKey: preference)
        if !granted { reset() }
    }

    func checkPermission() async {
        guard !requesting, enabled || denied else { return }
        let granted = await manager.isAuthorized()
        guard !Task.isCancelled, !requesting else { return }
        denied = !granted
        if enabled && !granted {
            enabled = false
            UserDefaults.standard.set(false, forKey: preference)
            reset()
        }
    }

    func reset() {
        endBackground()
        destination = nil
        let center = UNUserNotificationCenter.current()
        center.removeAllPendingNotificationRequests()
        center.removeAllDeliveredNotifications()
    }

    func endBackground() {
        lookups.values.forEach { $0.cancel() }
        lookups.removeAll()
        manager.endBackgroundGraceTask()
    }

    func update(from previous: ShellSnapshot, to current: ShellSnapshot, session: EnvironmentSession,
                inBackground: Bool, timeline: ThreadTimeline?, canOperate: Bool, live: LiveWorkspace? = nil) {
        guard enabled, previous.threads != current.threads else { return }
        let server = session.profile.id.uuidString
        for event in current.notificationChanges(since: previous) {
            switch event {
            case .clear(let thread, let request):
                lookups.removeValue(forKey: thread)?.cancel()
                manager.clearPendingApprovalNotification(approvalId: request, serverId: server, sessionId: thread.rawValue)
            case .pending(let thread, let summary):
                guard inBackground else { continue }
                let scope = DeliveryScope(profile: session.profile, threadId: thread.id)
                if !canOperate || summary.kind == "user_input" || summary.id == nil {
                    post(summary, in: scope, approval: nil)
                } else if let timeline, timeline.threadId == thread.id,
                          let request = timeline.pendingRequests.first(where: { $0.id == summary.id && $0.approval != nil }) {
                    let approval = NotificationApproval(scope: scope, summary: summary, request: request, canOperate: canOperate)
                    post(summary, in: scope, approval: approval)
                } else if let live {
                    // 列表早于详情到达或当前正在看其他会话。仅取该请求的首窗，不切换订阅。
                    lookups[thread.id] = Task { [weak self] in
                        let result = try? await live.notificationThread(thread)
                        guard let self, !Task.isCancelled else { return }
                        lookups[thread.id] = nil
                        guard let result else { return }
                        let fresh = ThreadTimeline(snapshot: result.snapshot)
                        if let status = summary.id.flatMap(fresh.requestStatus), status != "pending" { return }
                        let approval = fresh.pendingRequests.first { $0.id == summary.id }.flatMap {
                            NotificationApproval(scope: scope, summary: summary, request: $0, canOperate: result.access.canOperate)
                        }
                        post(summary, in: scope, approval: approval)
                    }
                }
            case .completed(let thread):
                guard inBackground else { continue }
                manager.postCompletionNotification(serverId: server, sessionId: thread.rawValue,
                                                   sessionTitle: HostIdentity.identity.appName, preview: "")
            }
        }
    }

    private func post(_ summary: ThreadListing.PendingRequest, in scope: DeliveryScope, approval: NotificationApproval?) {
        let question = summary.kind == "user_input"
        let context = ApprovalNotificationContext(serverId: scope.connectionId.uuidString, profileName: "",
                                                  sessionId: scope.threadId.rawValue, approvalId: summary.id ?? "",
                                                  executionGeneration: nil, choices: approval?.choices ?? [],
                                                  isCanonical: approval != nil, revision: approval?.revision)
        let hint = approval == nil ? "点按返回会话查看详情。" : "点按查看详情，或长按通知并解锁后处理。"
        let title = question ? HostIdentity.identity.appName : ApprovalPrompt.actionName(summary.kind)
        manager.postApprovalNotification(context: context, sessionTitle: title,
                                         commandSummary: hint, headline: question ? "等待回答" : "需要审批")
    }
}

extension ApprovalPrompt {
    static func actionName(_ kind: String) -> String {
        switch kind {
        case "command": return "执行命令"
        case "file-change": return "修改文件"
        case "file-read": return "读取文件"
        case "mcp-elicitation": return "工具请求"
        default: return "申请权限"
        }
    }
}
