import AgentAppCore
import Combine
import Foundation
import T3ClientCore

protocol InteractionCommands: Sendable {
    func perform(_ command: InteractionCommand, scope: DeliveryScope, windowID: UUID) async throws
    func checkInteractions(_ targets: Set<InteractionID>, scope: DeliveryScope, windowID: UUID) async throws -> ThreadTimeline
}

extension LiveWorkspace: InteractionCommands {}

/// 交互草稿按授权和线程隔离。切走时只取消当前代次的网络操作，重连不会自动作答。
@MainActor
final class InteractionStore: ObservableObject {
    struct QueueEdit {
        let original: QueuedMessage
        var text: String
    }

    struct Reply {
        let original: PendingRequest
        var answers: [String: QuestionDraft] = [:]
        var attachments: [String: [MessageDispatch.Attachment]] = [:]
        var feedback = ""
    }

    struct Attempt {
        enum Phase { case submitting, submitted, uncertain, retryable }
        let command: InteractionCommand
        var phase: Phase
    }

    struct LocalState {
        var edits: [RunID: QueueEdit] = [:]
        var replies: [String: Reply] = [:]
        var attempts: [InteractionID: Attempt] = [:]

        var targets: Set<InteractionID> {
            Set(attempts.keys).union(edits.keys.map(InteractionID.queue)).union(replies.keys.map(InteractionID.request))
        }
    }

    @Published private(set) var scope: DeliveryScope?
    @Published private(set) var queue: [QueuedMessage] = []
    @Published private(set) var requests: [PendingRequest] = []
    @Published private(set) var local = LocalState()
    @Published private(set) var canOperate = false
    @Published private(set) var checking = false
    @Published private(set) var notice: String?
    @Published private(set) var needsDetails = false
    @Published private(set) var connected = false

    private var saved: [DeliveryScope: LocalState] = [:]
    private struct QuestionTransfer {
        let files: AttachmentTransferStore
        let observation: AnyCancellable
    }
    // 只持有当前授权和线程的上传。内联卡片与请求面板共用相同的队列及重试状态。
    private var transfers: [String: [String: QuestionTransfer]] = [:]
    private var channel: (any InteractionCommands)?
    private var windowID: UUID?
    private var generation = UUID()
    private var tasks: [InteractionID: Task<Void, Never>] = [:]
    private var checkTask: Task<Void, Never>?
    private var checkedMissing = false
    private var known = Set<InteractionID>()
    private var lastSequence: UInt64 = 0
    private var lastRevision: UInt64 = 0

    var detachedEdits: [QueueEdit] {
        local.edits.values.filter { edit in !queue.contains { $0.id == edit.original.id } }
    }

    func select(_ next: DeliveryScope?) {
        guard next != scope else { return }
        disconnect()
        for id in Array(transfers.keys) { clearTransfers(id) }
        if let scope { saved[scope] = local.targets.isEmpty ? nil : local }
        scope = next
        queue = []
        requests = []
        local = next.flatMap { saved.removeValue(forKey: $0) } ?? LocalState()
        known = local.targets
        needsDetails = false
        notice = nil
    }

    func disconnect() {
        generation = UUID()
        tasks.values.forEach { $0.cancel() }
        tasks.removeAll()
        checkTask?.cancel()
        checkTask = nil
        channel = nil
        windowID = nil
        checking = false
        connected = false
        canOperate = false
        checkedMissing = false
        for id in Array(local.attempts.keys) { local.attempts[id]?.phase = .uncertain }
    }

    func update(_ timeline: ThreadTimeline, in address: DeliveryScope, shell: ShellSnapshot,
                canOperate: Bool, channel: any InteractionCommands) {
        guard address == scope, timeline.threadId == address.threadId, timeline.synchronized else { return }
        let writable = canOperate && !timeline.controls(in: shell).archived
        if windowID != timeline.windowID || (self.canOperate && !writable) { disconnect() }
        self.channel = channel
        windowID = timeline.windowID
        if !connected { connected = true }
        if self.canOperate != writable { self.canOperate = writable }
        let missing = known.union(local.targets).filter { !timeline.containsInteraction($0) }
        let shellPending = shell.thread(address.threadId)?.pendingRuntimeRequest != nil && timeline.pendingRequestCount == 0
        apply(timeline)
        let incomplete = !missing.isEmpty || shellPending || timeline.missingInteractionDetails
        if needsDetails != incomplete { needsDetails = incomplete }
        if incomplete && !checkedMissing {
            checkedMissing = true
            check(including: missing)
        }
        if !incomplete { checkedMissing = false }
    }

    private func apply(_ timeline: ThreadTimeline) {
        lastSequence = timeline.sequence
        lastRevision = timeline.interactionRevision
        let currentQueue = timeline.queuedMessages
        let currentRequests = timeline.pendingRequests
        if currentQueue != queue { queue = currentQueue }
        if currentRequests != requests {
            for request in requests where !currentRequests.contains(request) { clearTransfers(request.id) }
            requests = currentRequests
        }
        for target in known.union(local.targets) where timeline.containsInteraction(target) {
            switch target {
            case .request(let id):
                if let status = timeline.requestStatus(id), ["resolved", "expired", "cancelled"].contains(status) {
                    local.replies[id] = nil
                    finish(target)
                    switch status {
                    case "expired": notice = "请求已过期"
                    case "cancelled": notice = "请求已取消"
                    default: notice = "请求已处理"
                    }
                } else if let attempt = local.attempts[target], !attempt.command.matches(timeline) {
                    finish(target)
                    notice = T3Error.requestChanged.localizedDescription
                }
            case .queue(let id):
                reconcileQueue(id, in: timeline)
            }
        }
        known = timeline.openInteractions
    }

    private func reconcileQueue(_ id: RunID, in timeline: ThreadTimeline) {
        let target = InteractionID.queue(id)
        let command = local.attempts[target]?.command
        guard let item = queue.first(where: { $0.id == id }) else {
            if let edit = local.edits[id], edit.text == edit.original.text { local.edits[id] = nil }
            if command != nil || known.contains(target) {
                // 转为追加消息时，主机会先取消原排队运行，再把用户消息并入正在执行的任务。
                let withdrawn = command?.sendsImmediately == false && timeline.runStatus(id) == "cancelled"
                notice = withdrawn ? "排队项已撤回" : "该项已离开队列"
            }
            finish(target)
            return
        }
        guard let command, !command.matches(timeline) else { return }
        finish(target)
        if command.sendsImmediately && item.sendingWhenReady {
            notice = "当前任务就绪后立即发送"
        } else if let text = command.text, item.text == text, item.messageId == local.edits[id]?.original.messageId {
            local.edits[id] = nil
            notice = "排队内容已更新"
        } else { notice = T3Error.queueChanged.localizedDescription }
    }

    private func finish(_ target: InteractionID) {
        tasks.removeValue(forKey: target)?.cancel()
        if local.attempts[target] != nil { local.attempts[target] = nil }
    }

    func beginEditing(_ item: QueuedMessage) {
        guard canAct(.queue(item.id)), item.canEdit, let text = item.text, queue.contains(item) else { return }
        local.edits[item.id] = QueueEdit(original: item, text: text)
    }

    func sendNow(_ item: QueuedMessage) {
        guard let scope, queue.contains(item), local.edits[item.id] == nil,
              let command = item.sendNow() else { return }
        submit(command, in: scope)
    }

    func edit(_ text: String, for id: RunID) {
        guard local.attempts[.queue(id)] == nil else { return }
        local.edits[id]?.text = text
    }

    func discardEdit(_ id: RunID) {
        guard local.attempts[.queue(id)] == nil else { return }
        local.edits[id] = nil
    }

    func reply(to request: PendingRequest) -> Reply {
        local.replies[request.id] ?? Reply(original: request)
    }

    func transfer(for request: PendingRequest, question: String) -> AttachmentTransferStore? {
        guard requests.contains(request), request.questions.contains(where: { $0.id == question }) else { return nil }
        if let existing = transfers[request.id]?[question] { return existing.files }
        let files = AttachmentTransferStore()
        let observation = files.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        transfers[request.id, default: [:]][question] = QuestionTransfer(files: files, observation: observation)
        return files
    }

    func awaitingFiles(_ id: String) -> Bool {
        transfers[id]?.values.contains { $0.files.blocked || $0.files.picker != nil || $0.files.error != nil } == true
    }

    private func clearTransfers(_ id: String) {
        guard let previous = transfers.removeValue(forKey: id) else { return }
        for entry in previous.values { entry.files.reset() }
    }

    func attach(_ item: MessageDispatch.Attachment, to request: PendingRequest, question: String,
                in address: DeliveryScope, from transfer: AttachmentTransferStore) {
        guard address == scope, transfers[request.id]?[question]?.files === transfer else { return }
        var next = reply(to: request)
        guard next.original == request else { return }
        next.attachments[question, default: []].append(item)
        updateReply(next)
    }

    func updateReply(_ reply: Reply) {
        let request = reply.original
        guard requests.contains(request), local.attempts[.request(request.id)] == nil else { return }
        local.replies[request.id] = reply
    }

    func discardReply(_ id: String) {
        guard local.attempts[.request(id)] == nil else { return }
        clearTransfers(id)
        local.replies[id] = nil
    }

    func canAct(_ target: InteractionID) -> Bool {
        canOperate && !checking && local.attempts[target] == nil && known.contains(target)
    }

    func submit(_ command: InteractionCommand, in address: DeliveryScope) {
        guard canAct(command.target) else { return }
        send(command, in: address)
    }

    func submitNotification(_ context: ApprovalNotificationContext, choice: String, thread: ThreadListing) {
        guard let scope, context.isCanonical, context.serverId == scope.connectionId.uuidString,
              context.sessionId == scope.threadId.rawValue, thread.id == scope.threadId, !thread.isSubagent,
              let pending = thread.pendingRuntimeRequest, pending.id == context.approvalId,
              let request = requests.first(where: { $0.id == context.approvalId }) else {
            notice = "该审批已处理或失效，请查看最新请求。"
            return
        }
        guard local.attempts[.request(request.id)] == nil else { return }
        guard canAct(.request(request.id)), local.replies[request.id] == nil,
              let revision = context.revision, context.choices.contains(choice),
              let approval = NotificationApproval(scope: scope, summary: pending, request: request, canOperate: canOperate),
              approval.choices == context.choices, let command = approval.decision(choice, matching: revision) else {
            notice = "审批状态已变化，请在会话中核对。"
            return
        }
        // 与卡片共用一次提交、发送前快照复核和等待服务端确认的状态。
        submit(command, in: scope)
    }

    func retry(_ target: InteractionID, in address: DeliveryScope) {
        guard let attempt = local.attempts[target], attempt.phase == .retryable else { return }
        send(attempt.command, in: address)
    }

    private func send(_ command: InteractionCommand, in address: DeliveryScope) {
        let target = command.target
        guard scope == address, canOperate, !checking, tasks[target] == nil, let channel, let windowID else { return }
        if case .request(let id) = target {
            let files = local.replies[id]?.attachments.filter { !$0.value.isEmpty } ?? [:]
            guard !awaitingFiles(id), (command.attachmentsByQuestionId ?? [:]) == files else { return }
        }
        let token = generation
        notice = nil
        local.attempts[target] = Attempt(command: command, phase: .submitting)
        tasks[target] = Task { [weak self] in
            do {
                try await channel.perform(command, scope: address, windowID: windowID)
                guard let self, self.generation == token,
                      self.local.attempts[target]?.command.commandId == command.commandId else { return }
                self.tasks[target] = nil
                self.local.attempts[target]?.phase = .submitted
            } catch {
                guard let self, self.generation == token,
                      self.local.attempts[target]?.command.commandId == command.commandId else { return }
                self.tasks[target] = nil
                let issue = error as? T3Error ?? .network
                self.notice = issue.localizedDescription
                switch issue {
                case .queueChanged, .requestChanged, .commandRejected:
                    self.finish(target)
                    if issue == .commandRejected { self.check() }
                case .operateDenied, .readDenied, .sessionRevoked, .sessionExpired, .sessionChanged, .environmentChanged:
                    self.finish(target)
                    self.canOperate = false
                default:
                    self.local.attempts[target]?.phase = .uncertain
                }
            }
        }
    }

    func check(including missing: Set<InteractionID> = []) {
        guard let scope, let channel, let windowID, !checking else { return }
        let token = generation
        let targets = known.union(local.targets).union(missing)
        let attempts = local.attempts.filter { $0.value.phase != .submitting }
        checking = true
        checkTask = Task { [weak self] in
            do {
                let verified = try await channel.checkInteractions(targets, scope: scope, windowID: windowID)
                guard let self, self.generation == token else { return }
                self.checking = false
                guard verified.threadId == scope.threadId, verified.windowID == windowID,
                      verified.sequence >= self.lastSequence, verified.interactionRevision >= self.lastRevision else { return }
                self.apply(verified)
                for (target, attempt) in attempts where self.local.attempts[target]?.command == attempt.command &&
                    attempt.command.matches(verified) {
                    self.local.attempts[target]?.phase = .retryable
                }
            } catch {
                guard let self, self.generation == token else { return }
                self.checking = false
                self.notice = (error as? T3Error ?? .network).localizedDescription
            }
        }
    }
}
