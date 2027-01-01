import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif

public enum ThreadNotificationChange: Equatable, Sendable {
    case clear(ThreadID, String)
    case pending(ThreadListing, ThreadListing.PendingRequest)
    case completed(ThreadID)
}

extension ShellSnapshot {
    /// 只比较同一连接的连续列表。当前线程和其他项目共用这一条事件源。
    public func notificationChanges(since previous: ShellSnapshot) -> [ThreadNotificationChange] {
        var before = Dictionary(uniqueKeysWithValues: previous.threads.filter { !$0.isSubagent }.map { ($0.id, $0) })
        var result: [ThreadNotificationChange] = []
        for thread in threads where !thread.isSubagent {
            let old = before.removeValue(forKey: thread.id)
            guard old != thread else { continue }
            if old?.pendingRuntimeRequest != thread.pendingRuntimeRequest {
                if let pending = old?.pendingRuntimeRequest { result.append(.clear(thread.id, pending.id ?? "")) }
                if let pending = thread.pendingRuntimeRequest { result.append(.pending(thread, pending)) }
            }
            guard let old, old.isExecuting || old.waitingForInput || old.latestRunId != thread.latestRunId,
                  case .completed? = thread.attention(after: nil) else { continue }
            result.append(.completed(thread.id))
        }
        for thread in before.values {
            if let pending = thread.pendingRuntimeRequest { result.append(.clear(thread.id, pending.id ?? "")) }
        }
        return result
    }
}

/// 通知仅携带版本摘要。解锁后用当前授权、列表和请求卡片重新生成，再交给常规答复管线。
public struct NotificationApproval: Sendable {
    private struct Version: Encodable {
        let scope: DeliveryScope
        let summary: ThreadListing.PendingRequest
        let request: RuntimeRequest
        let item: TurnItemID
        let providerTurnId: String?
        let ordinal: UInt64?
        let prompt: ApprovalPrompt
    }

    public let revision: String
    public let choices: [String]
    private let request: PendingRequest
    private let summary: ThreadListing.PendingRequest
    private let options: [String: ApprovalPrompt.Option]

    public init?(scope: DeliveryScope, summary: ThreadListing.PendingRequest, request: PendingRequest, canOperate: Bool) {
        guard canOperate, scope.threadId == request.threadId, summary.id == request.id,
              summary.kind == request.request.kind, request.mode == .live, let form = request.form,
              let prompt = request.approval, prompt.fullAccessOverride == nil, prompt.pushHooks == nil else { return nil }
        let mapping = [("once", "accept"), ("session", "acceptForSession"), ("deny", "decline")]
        let offered = prompt.choices
        var allowed: [String: ApprovalPrompt.Option] = [:]
        for (key, decision) in mapping {
            allowed[key] = offered.first { $0.decision == decision && $0.warning == nil }
        }
        guard !allowed.isEmpty else { return nil }
        self.options = allowed
        self.choices = mapping.map { $0.0 }.filter { allowed[$0] != nil }
        self.summary = summary
        self.request = request
        #if canImport(CryptoKit)
        let version = Version(scope: scope, summary: summary, request: request.request, item: form.id,
                              providerTurnId: form.providerTurnId, ordinal: form.ordinal, prompt: prompt)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let bytes = try? encoder.encode(version) else { return nil }
        revision = Data(SHA256.hash(data: bytes)).base64EncodedString()
        #else
        return nil
        #endif
    }

    public func decision(_ choice: String, matching revision: String) -> InteractionCommand? {
        guard self.revision == revision, let option = options[choice], var command = request.decide(option) else { return nil }
        command.notificationRequest = summary
        return command
    }
}
