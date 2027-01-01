import Foundation

public struct QueuedAttachment: Codable, Hashable, Identifiable, Sendable {
    public let type: String?
    public let id: String
    public let name: String
    public let sizeBytes: UInt64?
    public let mimeType: String?

    public var isImage: Bool {
        if type == "image" || mimeType?.lowercased().hasPrefix("image/") == true { return true }
        return ["png", "jpeg", "jpg", "webp", "gif", "heic", "heif", "bmp", "tiff"].contains((name as NSString).pathExtension.lowercased())
    }
}

public struct QueuedMessage: Identifiable, Hashable, Sendable {
    public let id: RunID
    public let threadId: ThreadID
    public let messageId: MessageID?
    public let position: Int?
    public let held: Bool
    public let text: String?
    public let attachments: [QueuedAttachment]
    public let canEdit: Bool
    public let sendingWhenReady: Bool
    fileprivate let activeRunId: RunID?
    private let updatedAt: String?

    init(run: ThreadRun, message: ThreadMessage?, activeRunId: RunID?) {
        id = run.id
        threadId = run.threadId
        messageId = run.userMessageId
        position = run.queuePosition
        held = run.queueHeld == true
        self.activeRunId = activeRunId
        sendingWhenReady = run.steerWhenReadyRunId != nil
        if let message, message.role == .user, message.threadId == run.threadId,
           message.id == run.userMessageId, message.runId == run.id.rawValue {
            text = message.text
            attachments = message.attachments ?? []
            updatedAt = message.updatedAt
            canEdit = message.context?.guest == nil && message.notification == nil && message.delegatedCompletion == nil
        } else {
            text = nil
            attachments = []
            updatedAt = nil
            canEdit = false
        }
    }

    public func sameRevision(as other: QueuedMessage) -> Bool {
        id == other.id && threadId == other.threadId && messageId == other.messageId &&
            text == other.text && updatedAt == other.updatedAt && attachments == other.attachments && canEdit == other.canEdit &&
            sendingWhenReady == other.sendingWhenReady
    }

    public func edit(_ replacement: String) -> InteractionCommand? {
        guard canEdit, replacement != text, !replacement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return InteractionCommand(queue: self, action: .edit(replacement))
    }

    public func cancel() -> InteractionCommand? {
        guard text != nil else { return nil }
        return InteractionCommand(queue: self, action: .cancel)
    }

    public func sendNow() -> InteractionCommand? {
        guard canEdit, !sendingWhenReady else { return nil }
        return InteractionCommand(queue: self, action: .sendNow)
    }
}

public struct PendingRequest: Identifiable, Equatable, Sendable {
    public enum Mode: Equatable, Sendable {
        case live, message, unavailable(String)
    }

    public let threadId: ThreadID
    let request: RuntimeRequest
    let form: RequestForm?
    public var id: String { request.id }
    public var isQuestion: Bool { request.kind == "user_input" }
    public var approval: ApprovalPrompt? { form?.approval }
    public var questions: [InputQuestion] { form?.questions ?? [] }
    public var supportsFeedback: Bool {
        mode == .live && request.responseCapability?.supportsFeedback == true &&
            approval?.choices.contains(where: { $0.decision == "decline" }) == true
    }

    public var mode: Mode {
        guard request.status == "pending", let capability = request.responseCapability else {
            return .unavailable("此请求未提供可用的答复方式。")
        }
        if capability.type == "not_resumable" {
            return .unavailable(capability.reason ?? "此请求已无法恢复。")
        }
        guard let form, form.matches(request) else { return .unavailable("尚未取得匹配的请求详情。") }
        if capability.type == "message" && isQuestion { return .message }
        if capability.type == "live", capability.providerSessionId?.isEmpty == false {
            if let approval, approval.choices.isEmpty { return .unavailable("当前授权下没有可用的审批选项。") }
            return .live
        }
        return .unavailable("请在电脑上处理此请求。")
    }

    public func decide(_ option: ApprovalPrompt.Option, feedback: String = "") -> InteractionCommand? {
        guard mode == .live, approval?.choices.contains(option) == true else { return nil }
        let reason = feedback.trimmingCharacters(in: .whitespacesAndNewlines)
        guard reason.isEmpty || (supportsFeedback && option.decision == "decline") else { return nil }
        return InteractionCommand(request: self, decision: option.decision, feedback: reason.isEmpty ? nil : reason)
    }

    public func canAnswer(_ drafts: [String: QuestionDraft]) -> Bool { answers(drafts) != nil }

    public func answer(_ drafts: [String: QuestionDraft],
                       attachments: [String: [MessageDispatch.Attachment]] = [:]) -> InteractionCommand? {
        guard let values = answers(drafts), Set(attachments.keys).isSubset(of: Set(questions.map(\.id))) else { return nil }
        let included = attachments.filter { !$0.value.isEmpty }
        return InteractionCommand(request: self, answers: values, attachments: included.isEmpty ? nil : included)
    }

    private func answers(_ drafts: [String: QuestionDraft]) -> [String: QuestionAnswer]? {
        guard isQuestion, mode == .live || mode == .message,
              Set(drafts.keys).isSubset(of: Set(questions.map(\.id))) else { return nil }
        var result: [String: QuestionAnswer] = [:]
        var hasReply = false
        for question in questions {
            let draft = drafts[question.id] ?? QuestionDraft(for: question)
            guard let answer = draft.answer(for: question) else {
                if question.optional && draft.selections.isEmpty && draft.text.isEmpty { continue }
                return nil
            }
            switch answer {
            case .single(let text):
                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { hasReply = true }
                else if mode == .message && !question.optional { return nil }
            case .multiple:
                // message 模式下，空的可选多选表示“都不选”。
                hasReply = true
            }
            result[question.id] = answer
        }
        return mode == .message && !hasReply ? nil : result
    }
}

public enum InteractionID: Hashable, Sendable {
    case queue(RunID)
    case request(String)
}

/// 保留发起操作时看见的目标版本。线上只编码 v2 允许的命令字段，文字编辑不发送 attachments。
public struct InteractionCommand: RPCPayload, Equatable {
    public static let method = MessageDispatch.method
    public let commandId = CommandID(UUID().uuidString)!
    public let threadId: ThreadID
    public let target: InteractionID
    let originalQueue: QueuedMessage?
    let originalRequest: PendingRequest?
    var notificationRequest: ThreadListing.PendingRequest?
    private let type: String
    private let runId: RunID?
    private let queuedRunId: RunID?
    fileprivate let targetRunId: RunID?
    public var sendsImmediately: Bool { queuedRunId != nil || type == "queued-run.start" }
    private let requestId: String?
    public let text: String?
    private let decision: String?
    private let feedback: String?
    private let answers: [String: QuestionAnswer]?
    let attachmentsByQuestionId: [String: [MessageDispatch.Attachment]]?

    private enum CodingKeys: CodingKey {
        case type, commandId, threadId, runId, queuedRunId, targetRunId, requestId, text, decision, feedback, answers
        case attachmentsByQuestionId
    }

    fileprivate enum QueueAction { case edit(String), cancel, sendNow }

    fileprivate init(queue: QueuedMessage, action: QueueAction) {
        originalQueue = queue
        originalRequest = nil
        // 复用主机队列中的原消息及附件。运行中追加给当前轮，停止时直接启动目标项。
        switch action {
        case .edit(let replacement):
            type = "queued-run.edit"
            text = replacement
            targetRunId = nil
        case .cancel:
            type = "queued-run.cancel"
            text = nil
            targetRunId = nil
        case .sendNow:
            type = queue.activeRunId == nil ? "queued-run.start" : "queued-message.promote-to-steer"
            text = nil
            targetRunId = queue.activeRunId
        }
        target = .queue(queue.id)
        threadId = queue.threadId
        runId = targetRunId == nil ? queue.id : nil
        queuedRunId = targetRunId == nil ? nil : queue.id
        requestId = nil
        decision = nil
        feedback = nil
        answers = nil
        attachmentsByQuestionId = nil
    }

    fileprivate init(request: PendingRequest, decision: String? = nil, feedback: String? = nil,
                     answers: [String: QuestionAnswer]? = nil, attachments: [String: [MessageDispatch.Attachment]]? = nil) {
        originalQueue = nil
        originalRequest = request
        type = "runtime-request.respond"
        target = .request(request.id)
        threadId = request.threadId
        runId = nil
        queuedRunId = nil
        targetRunId = nil
        text = nil
        requestId = request.id
        self.decision = decision
        self.feedback = feedback
        self.answers = answers
        attachmentsByQuestionId = attachments
    }

    public func matches(_ timeline: ThreadTimeline) -> Bool {
        guard timeline.threadId == threadId else { return false }
        if let originalQueue {
            if sendsImmediately && targetRunId != timeline.activeRunId { return false }
            return timeline.queuedMessages.contains(where: originalQueue.sameRevision)
        }
        if let originalRequest { return timeline.pendingRequests.contains(originalRequest) }
        return false
    }

    var conflict: T3Error { originalRequest == nil ? .queueChanged : .requestChanged }
}

extension ThreadTimeline {
    public var openInteractions: Set<InteractionID> {
        Set(pendingRequests.map { InteractionID.request($0.id) } + queuedMessages.map { InteractionID.queue($0.id) })
    }

    public func containsInteraction(_ target: InteractionID) -> Bool {
        switch target {
        case .queue(let id): return runStatus(id) != nil
        case .request(let id): return requestStatus(id) != nil
        }
    }

    func matches(_ command: InteractionCommand, in shell: ShellSnapshot) -> Bool {
        let controls = controls(in: shell)
        guard !controls.archived, command.matches(self) else { return false }
        if let expected = command.notificationRequest {
            guard let current = shell.thread(threadId), !current.isSubagent,
                  current.pendingRuntimeRequest == expected else { return false }
        }
        guard command.sendsImmediately else { return true }
        if let active = command.targetRunId { return controls.activeRunId == active }
        guard let thread = shell.thread(threadId) else { return false }
        return thread.activeRunId == nil && !thread.isExecuting && !thread.waitingForInput && pendingRequestCount == 0
    }
}
