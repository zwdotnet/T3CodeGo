import Combine
import Foundation
import T3ClientCore

protocol ConversationCommands: Sendable {
    func dispatch(_ message: MessageDispatch, scope: DeliveryScope, windowID: UUID) async throws -> DispatchResult
    func verify(_ id: MessageID, scope: DeliveryScope, windowID: UUID) async throws -> Bool
    func interrupt(runId: RunID, scope: DeliveryScope, windowID: UUID) async throws
}

extension LiveWorkspace: ConversationCommands {}

/// 聊天列表只订阅发送与中断状态，输入法每次修改草稿不触发列表重绘。
@MainActor
final class TurnFeedback: ObservableObject {
    @Published var sendingSince: Date?
    @Published private(set) var awaitingRunSince: Date?

    // shell 与线程订阅分别抵达，消息已确认而运行尚未到达时仍要有反馈。
    func track(_ timeline: ThreadTimeline?, listing: ThreadListing? = nil) {
        let active = ["preparing", "starting", "running", "waiting"]
        let shellActive = listing?.activeRunId != nil || active.contains(listing?.status ?? "") ||
            active.contains(listing?.activityRunStatus ?? "")
        let streaming = timeline?.rows.last { !$0.isInherited && ($0.kind == .assistant || $0.kind == .user) }?.streaming == true
        let awaiting = timeline?.activeRunId == nil && (shellActive || streaming)
        if awaiting && awaitingRunSince == nil { awaitingRunSince = sendingSince ?? Date() }
        if !awaiting && awaitingRunSince != nil { awaitingRunSince = nil }
    }
    @Published var stopping = false
}

/// 输入变化只刷新输入栏。磁盘队列在切换线程后继续提交，网络动作随当前选择失效。
@MainActor
final class ComposerStore: ObservableObject {
    enum Availability: Equatable {
        case syncing, offline, readOnly, archived, busy, ready
    }

    @Published private(set) var scope: DeliveryScope?
    @Published private(set) var draft = MessageDraft.empty
    @Published private(set) var restored = false
    @Published private(set) var availability = Availability.syncing
    @Published private(set) var pending: [MessageDispatch] = []
    @Published private(set) var pendingLaunch: ThreadLaunch?
    @Published private(set) var committing = false
    @Published private(set) var sending: MessageID?
    @Published private(set) var submitted = Set<MessageID>()
    @Published private(set) var checking: MessageID?
    @Published private(set) var retryable: MessageID?
    @Published private(set) var delivered: MessageID?
    @Published private(set) var interruptible: RunID?
    @Published private(set) var interrupting: RunID? {
        didSet {
            if (interrupting != nil) != feedback.stopping { feedback.stopping = interrupting != nil }
        }
    }
    let feedback = TurnFeedback()
    @Published private(set) var issue: T3Error?
    @Published private(set) var storageIssue = false

    private let storage: DeliveryStore
    private var disk: Task<Void, Never>?
    private var unsaved: [DeliveryScope: MessageDraft] = [:]
    private var observed = Set<MessageID>()
    private var cleaning = Set<MessageID>()
    private var selection = UUID()
    private var generation = UUID()
    private var channel: (any ConversationCommands)?
    private var window: UUID?
    private var sendTask: Task<Void, Never>?
    private var checkTask: Task<Void, Never>?
    private var stopTask: Task<Void, Never>?

    init(storage: DeliveryStore = DeliveryStore()) { self.storage = storage }

    private var available: Bool { restored && !committing && sending == nil && checking == nil }
    private var queueAvailable: Bool { availability == .busy && interruptible != nil && interrupting == nil && available }
    var canStart: Bool { availability == .ready && available }
    var canSend: Bool { canStart && draft.hasContent }
    var canQueue: Bool { queueAvailable && draft.hasContent }
    var canCheck: Bool { channel != nil && sending == nil && checking == nil && !committing && !storageIssue }

    func select(_ next: DeliveryScope?) {
        guard next != scope else { return }
        disconnect()
        selection = UUID()
        scope = next
        restored = false
        draft = .empty
        pending = []
        pendingLaunch = nil
        committing = false
        issue = nil
        storageIssue = false
        delivered = nil
        observed = []
        cleaning = []
        if let next { restore(next) }
    }

    func disconnect(offline: Bool = false) {
        feedback.track(nil)
        if feedback.sendingSince != nil { feedback.sendingSince = nil }
        generation = UUID()
        sendTask?.cancel()
        checkTask?.cancel()
        stopTask?.cancel()
        channel = nil
        window = nil
        sending = nil
        submitted = []
        checking = nil
        retryable = nil
        interruptible = nil
        interrupting = nil
        availability = offline ? .offline : .syncing
    }

    func update(_ timeline: ThreadTimeline, in address: DeliveryScope, shell: ShellSnapshot,
                canOperate: Bool, channel: any ConversationCommands) {
        guard address == scope, timeline.threadId == address.threadId else { return }
        if window != timeline.windowID || (self.channel != nil && !canOperate && availability != .readOnly) {
            disconnect()
        }
        self.channel = channel
        window = timeline.windowID
        let controls = timeline.controls(in: shell)
        feedback.track(timeline, listing: shell.thread(address.threadId))
        if controls.activeRunId != nil, feedback.sendingSince != nil { feedback.sendingSince = nil }
        let next: Availability
        if !canOperate { next = .readOnly }
        else if controls.archived { next = .archived }
        else { next = controls.canStart ? .ready : .busy }
        if availability != next { availability = next }
        let run = canOperate ? controls.activeRunId : nil
        if interruptible != run {
            stopTask?.cancel()
            interrupting = nil
            interruptible = run
        }
        if pending.isEmpty && restored { observed = timeline.confirmedUserMessageIDs }
        else { observed.formUnion(timeline.confirmedUserMessageIDs) }
        reconcile()
    }

    private func schedule(_ operation: @escaping @MainActor () async -> Void) {
        let previous = disk
        disk = Task {
            await previous?.value
            await operation()
        }
    }

    func localRecords() async throws -> [LocalDelivery] {
        await disk?.value
        return try await storage.allLocalRecords()
    }

    private func restore(_ address: DeliveryScope) {
        let token = selection
        schedule { [self] in
            do {
                let local = try await storage.load(address)
                guard selection == token else { return }
                draft = unsaved[address] ?? local.draft
                pending = local.pending
                pendingLaunch = local.launch
                restored = true
                storageIssue = unsaved[address] != nil
                reconcile()
            } catch {
                if selection == token { storageIssue = true }
            }
        }
    }

    func edit(_ text: String, in address: DeliveryScope) {
        guard text != draft.text else { return }
        update(text: text, attachments: draft.attachments, in: address)
    }

    func attach(_ attachment: MessageDispatch.Attachment, in address: DeliveryScope) {
        guard !committing, !draft.attachments.contains(where: { $0.id == attachment.id }) else { return }
        update(text: draft.text, attachments: draft.attachments + [attachment], in: address)
    }

    func removeAttachment(_ id: String, in address: DeliveryScope) {
        guard !committing, draft.attachments.contains(where: { $0.id == id }) else { return }
        update(text: draft.text, attachments: draft.attachments.filter { $0.id != id }, in: address)
    }

    private func update(text: String, attachments: [MessageDispatch.Attachment], in address: DeliveryScope) {
        guard scope == address, restored else { return }
        draft = MessageDraft(version: draft.version + 1, text: text, attachments: attachments)
        unsaved[address] = draft
        save(draft, in: address)
    }

    func launch(project: ProjectID, model: ThreadListing.Model, runtime: RuntimeMode, interaction: InteractionMode,
                perform: (ThreadLaunch, DeliveryScope) async throws -> Void) async -> Bool {
        guard let scope, available, pendingLaunch != nil || draft.hasContent else { return false }
        let token = selection
        let original = draft
        let firstAttempt = pendingLaunch == nil
        issue = nil
        committing = true
        defer { if selection == token { committing = false } }
        do {
            await disk?.value
            guard selection == token else { return false }
            let command: ThreadLaunch
            if let pendingLaunch {
                guard pendingLaunch.projectId == project else { throw T3Error.threadMismatch }
                command = pendingLaunch
            } else {
                command = try ThreadLaunch(projectId: project, threadId: scope.threadId, model: model,
                                           runtimeMode: runtime, interactionMode: interaction, text: original.text,
                                           attachments: original.attachments)
                try await storage.commitLaunch(command, in: scope, draft: original)
                guard selection == token else { return false }
                unsaved[scope] = nil
                draft = MessageDraft(version: original.version, text: "")
                pendingLaunch = command
            }
            do {
                try await perform(command, scope)
            } catch let problem as T3Error where firstAttempt && (problem == .attachmentLimit || problem == .attachmentUnsupported) {
                // 仅首次发送前的本地附件校验能证明本条消息从未发出。
                try await storage.finishLaunch(command, in: scope, rejected: true)
                let saved = try await storage.load(scope)
                guard selection == token else { return false }
                pendingLaunch = nil
                draft = saved.draft
                throw problem
            }
            try await storage.finishLaunch(command, in: scope)
            guard selection == token else { return false }
            pendingLaunch = nil
            return true
        } catch {
            guard selection == token else { return false }
            issue = error as? T3Error ?? .network
            if issue == .storage { storageIssue = true }
            return false
        }
    }

    func startAnotherThread(profile: ConnectionProfile) async {
        guard let scope, let pendingLaunch, available else { return }
        let token = selection
        committing = true
        defer { if selection == token { committing = false } }
        do {
            let next = try await storage.setAsideLaunch(pendingLaunch, in: scope, profile: profile)
            if selection == token { select(next) }
        } catch {
            if selection == token { issue = .storage }
        }
    }

    private func save(_ value: MessageDraft, in address: DeliveryScope) {
        schedule { [self] in
            guard unsaved[address] == value else { return }
            do {
                try await storage.save(value, in: address)
                if unsaved[address] == value { unsaved[address] = nil }
                if scope == address && draft == value { storageIssue = false }
            } catch {
                if scope == address { storageIssue = true }
            }
        }
    }

    func retryStorage() {
        guard let scope else { return }
        if !restored { restore(scope); return }
        storageIssue = false
        if let latest = unsaved[scope] { save(latest, in: scope) }
        reconcile()
    }

    func submit(in scope: DeliveryScope) {
        guard scope == self.scope, canSend else { return }
        commit(in: scope, after: nil)
    }

    func queue(in scope: DeliveryScope, after run: RunID) {
        guard scope == self.scope, canQueue, run == interruptible else { return }
        commit(in: scope, after: run)
    }

    private func commit(in scope: DeliveryScope, after run: RunID?) {
        committing = true
        if run == nil { feedback.sendingSince = Date() }
        issue = nil
        let value = draft
        let token = selection
        let request = generation
        schedule { [self] in
            do {
                let mode: MessageDispatch.DispatchMode.Kind = run == nil ? .startImmediately : .queueAfterActive
                let command = try await storage.enqueue(value, in: scope, mode: mode)
                if unsaved[scope] == value { unsaved[scope] = nil }
                guard selection == token else { return }
                if draft == value { draft = MessageDraft(version: value.version, text: "") }
                pending.append(command)
                committing = false
                storageIssue = false
                guard generation == request, interruptible == run, canDispatch(command) else {
                    feedback.sendingSince = nil
                    return
                }
                send(command, in: scope)
            } catch {
                guard selection == token else { return }
                committing = false
                feedback.sendingSince = nil
                storageIssue = true
            }
        }
    }

    func canDispatch(_ command: MessageDispatch) -> Bool {
        command.dispatchMode.type == .queueAfterActive ? queueAvailable : canStart
    }

    func retry(_ id: MessageID) {
        guard retryable == id, let scope,
              let command = pending.first(where: { $0.messageId == id }), canDispatch(command) else { return }
        send(command, in: scope)
    }

    private func send(_ command: MessageDispatch, in address: DeliveryScope) {
        guard let channel, let window, !observed.contains(command.messageId) else { reconcile(); return }
        let request = generation
        let id = command.messageId
        issue = nil
        delivered = nil
        retryable = nil
        submitted.remove(id)
        sending = id
        if command.dispatchMode.type == .startImmediately && feedback.sendingSince == nil { feedback.sendingSince = Date() }
        sendTask = Task { [weak self] in
            do {
                let result = try await channel.dispatch(command, scope: address, windowID: window)
                guard let self, self.generation == request, self.sending == id else { return }
                self.sending = nil
                switch result {
                case .submitted: self.submitted.insert(id)
                case .confirmed: self.confirm(id, in: address)
                }
            } catch {
                guard let self, self.generation == request, self.sending == id else { return }
                self.sending = nil
                self.feedback.sendingSince = nil
                self.failed(error)
            }
        }
    }

    func verify(_ id: MessageID) {
        guard canCheck, let channel, let window, let scope, pending.contains(where: { $0.messageId == id }) else { return }
        if observed.contains(id) { confirm(id, in: scope); return }
        let request = generation
        issue = nil
        retryable = nil
        checking = id
        checkTask = Task { [weak self] in
            do {
                let found = try await channel.verify(id, scope: scope, windowID: window)
                guard let self, self.generation == request, self.checking == id else { return }
                self.checking = nil
                if found { self.confirm(id, in: scope) }
                else { self.retryable = id }
            } catch {
                guard let self, self.generation == request, self.checking == id else { return }
                self.checking = nil
                self.failed(error)
            }
        }
    }

    private func reconcile() {
        guard let scope, !storageIssue else { return }
        for command in pending where observed.contains(command.messageId) { confirm(command.messageId, in: scope) }
    }

    private func confirm(_ id: MessageID, in address: DeliveryScope) {
        guard cleaning.insert(id).inserted else { return }
        observed.insert(id)
        if sending == id { sending = nil; sendTask?.cancel() }
        if feedback.sendingSince != nil { feedback.sendingSince = nil }
        if checking == id { checking = nil; checkTask?.cancel() }
        if retryable == id { retryable = nil }
        submitted.remove(id)
        delivered = id
        issue = nil
        let token = selection
        schedule { [self] in
            do {
                try await storage.confirm(id, in: address)
                guard selection == token else { return }
                pending.removeAll { $0.messageId == id }
                cleaning.remove(id)
            } catch {
                guard selection == token else { return }
                cleaning.remove(id)
                storageIssue = true
            }
        }
    }

    func interrupt(_ run: RunID, in scope: DeliveryScope) {
        guard scope == self.scope, let channel, let window, run == interruptible, interrupting == nil else { return }
        let request = generation
        interrupting = run
        issue = nil
        stopTask = Task { [weak self] in
            // 回执只表示中断请求已提交。按钮等待线程事件给出实际终态。
            do { try await channel.interrupt(runId: run, scope: scope, windowID: window) }
            catch {
                guard let self, self.generation == request, self.interrupting == run else { return }
                self.interrupting = nil
                self.failed(error)
            }
        }
    }

    private func failed(_ error: Error) {
        let problem = error as? T3Error ?? .network
        if [.operateDenied, .readDenied, .sessionRevoked, .sessionExpired, .sessionChanged, .environmentChanged].contains(problem) {
            disconnect()
            availability = .readOnly
        }
        issue = problem
    }
}
