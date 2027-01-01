import Foundation

/// 单个已选择的环境和线程。界面只接收合并后的状态，不参与帧分发。
public struct LiveUpdate: Sendable {
    public enum Phase: Equatable, Sendable { case connecting, synchronized, reconnecting }
    public let phase: Phase
    public let access: SessionAccess?
    public let shell: ShellSnapshot
    public let timeline: ThreadTimeline?
    public let loadingHistory: Bool
    public let historyIssue: T3Error?
    public internal(set) var selectionID: UUID?
    public internal(set) var openingThreadId: ThreadID?
}

public actor LiveWorkspace {
    private let session: EnvironmentSession
    private let connect: @Sendable (SocketUpgrade) throws -> any RPCSocket
    private var shell: ShellSnapshot
    private var timeline: ThreadTimeline?
    private struct OpeningThread {
        let id: ThreadID
        let projectId: ProjectID
        let saved: TimelineSlice?
    }
    private var opening: OpeningThread?
    private var selectionID: UUID?
    private var routes = RPCSubscriptions()
    private var socket: (any RPCSocket)?
    private var access: SessionAccess?
    private var phase: LiveUpdate.Phase = .connecting
    private var shellCaughtUp = false
    private var awaitingPong = false
    private var failures = 0
    private var epoch = UUID()
    private var historyRequest: HistoryRequest?
    private var historyIssue: T3Error?
    private var terminalError: T3Error?
    private var submitting = Set<CommandID>()
    private var changingRepository = false
    private var interacting = Set<InteractionID>()
    private var awaitingReceipt: [CommandID: ReceiptWaiter] = [:]
    private var publishTask: Task<Void, Never>?
    private var retryDelay: Task<Void, Never>?
    private var sink: (@MainActor @Sendable (LiveUpdate) -> Void)?

    #if canImport(Darwin)
    public init(session: EnvironmentSession, shell: ShellSnapshot, timeline: ThreadTimeline?) {
        self.init(session: session, shell: shell, timeline: timeline, connect: { NativeSocket($0) })
    }
    #endif

    init(session: EnvironmentSession, shell: ShellSnapshot, timeline: ThreadTimeline?,
         connect: @escaping @Sendable (SocketUpgrade) throws -> any RPCSocket) {
        self.session = session
        self.shell = shell
        self.timeline = timeline
        self.connect = connect
    }

    /// 断线只换 socket，不丢弃已应用的投影。宿主用任务的生命周期界定选择代次。
    public func run(_ receive: @escaping @MainActor @Sendable (LiveUpdate) -> Void) async throws {
        guard sink == nil else { throw T3Error.liveProtocol }
        sink = receive
        defer {
            publishTask?.cancel()
            publishTask = nil
            sink = nil
        }
        var refreshNeeded = false
        var lastRecovery: TimeInterval?
        while true {
            try Task.checkCancellation()
            do {
                if refreshNeeded {
                    try await refreshSnapshots()
                    refreshNeeded = false
                }
                let upgrade = try await session.upgrade()
                try Task.checkCancellation()
                try await listen(upgrade)
            } catch {
                try Task.checkCancellation()
                if let terminalError { throw terminalError }
                let failure = error as? T3Error ?? .network
                switch failure {
                case .liveProtocol, .threadMismatch:
                    let now = ProcessInfo.processInfo.systemUptime
                    if let lastRecovery, now - lastRecovery < 60 { throw failure }
                    lastRecovery = now
                    refreshNeeded = true
                case .network, .ticketExpired: break
                case .server(let status) where status == 429 || status >= 500: break
                default: throw failure
                }
                phase = .reconnecting
                access = nil
                publishTask?.cancel()
                failures = min(failures + 1, 8)
                let ceiling = min(30.0, 0.4 * pow(2, Double(failures - 1)))
                let seconds = Double.random(in: (ceiling / 2)...ceiling)
                let delay = Task<Void, Never> { try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }
                retryDelay = delay
                await publish()
                await withTaskCancellationHandler {
                    await delay.value
                } onCancel: {
                    delay.cancel()
                }
                retryDelay = nil
            }
        }
    }

    /// 路径恢复时重新核对会话并从两条流各自已应用的序号续订。
    public func networkRestored() {
        historyRequest = nil
        phase = .reconnecting
        access = nil
        retryDelay?.cancel()
        socket?.close()
    }

    /// 同一台电脑只更换线程订阅。省略 afterSequence 让服务器在这条流上给出首窗和同步标记。
    /// 先注销旧路由再发送 Interrupt，即使 A→B→A 的迟到包也不会进入新窗口。
    public func openThread(_ thread: ThreadListing, selectionID: UUID, restoring saved: TimelineSlice?) async throws {
        try Task.checkCancellation()
        guard let channel = socket, access != nil, terminalError == nil, shellCaughtUp,
              phase != .reconnecting else { throw T3Error.network }
        guard let listed = shell.thread(thread.id), !listed.isSubagent, listed.projectId == thread.projectId else {
            throw T3Error.threadUnavailable
        }
        let cancel = try routes.cancel(.thread)
        let subscribe = try routes.start(.thread, SubscribeThread(threadId: thread.id))
        let connection = epoch
        self.selectionID = selectionID
        opening = OpeningThread(id: thread.id, projectId: thread.projectId, saved: saved)
        timeline = nil
        historyRequest = nil
        historyIssue = nil
        phase = .connecting
        queuePublication()
        if let cancel { try await channel.send(cancel) }
        guard connection == epoch, self.selectionID == selectionID else { return }
        try await channel.send(subscribe)
    }

    private func refreshSnapshots() async throws {
        let fresh = try await session.shell()
        var replacement: ThreadTimeline?
        if let id = opening?.id ?? timeline?.threadId, let listing = fresh.snapshot.thread(id) {
            let bounded = try await session.thread(listing)
            replacement = ThreadTimeline(snapshot: bounded.snapshot, restoring: opening?.saved)
        }
        try Task.checkCancellation()
        shell = fresh.snapshot
        timeline = replacement
        opening = nil
        historyIssue = nil
    }

    private func listen(_ upgrade: SocketUpgrade) async throws {
        let channel = try connect(upgrade)
        let connection = UUID()
        epoch = connection
        socket = channel
        access = upgrade.access
        routes = RPCSubscriptions()
        shellCaughtUp = false
        timeline?.beginReplay()
        phase = .connecting
        awaitingPong = false
        let heartbeat = Task { await self.watch(connection, channel: channel) }
        defer {
            heartbeat.cancel()
            channel.close()
            for id in Array(awaitingReceipt.keys) { finish(id, with: .failure(.network)) }
            epoch = UUID()
            socket = nil
            historyRequest = nil
        }
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await channel.send(routes.start(.shell, SubscribeShell(afterSequence: shell.snapshotSequence)))
            if let timeline {
                let subscription = SubscribeThread(threadId: timeline.threadId, afterSequence: timeline.sequence)
                try await channel.send(routes.start(.thread, subscription))
            } else if let opening {
                try await channel.send(routes.start(.thread, SubscribeThread(threadId: opening.id)))
            }
            queuePublication()
            while true {
                let data = try await channel.receive()
                try Task.checkCancellation()
                if let terminalError { throw terminalError }
                try await consume(routes.decode(data), channel: channel)
            }
        } onCancel: {
            Task { await self.interrupt(connection) }
        }
    }

    private func interrupt(_ connection: UUID) async {
        guard connection == epoch, let socket else { return }
        // 发送阻塞时也要唤醒 receive。
        let deadline = Task {
            try await Task.sleep(nanoseconds: 250_000_000)
            socket.close()
        }
        defer {
            deadline.cancel()
            socket.close()
        }
        for stream in [RPCStream.thread, .shell] {
            guard connection == epoch else { return }
            if let data = try? routes.cancel(stream) { try? await socket.send(data) }
        }
    }

    private func watch(_ connection: UUID, channel: any RPCSocket) async {
        var pendingIntervals = 0
        do {
            while true {
                try await Task.sleep(nanoseconds: 15_000_000_000)
                guard connection == epoch else { return }
                pendingIntervals = phase == .synchronized ? 0 : pendingIntervals + 1
                if awaitingPong || pendingIntervals >= 3 { channel.close(); return }
                awaitingPong = true
                try await channel.send(JSONEncoder().encode(RPCControl("Ping")))
            }
        } catch {
            if !Task.isCancelled { channel.close() }
        }
    }

    private func consume(_ frame: RPCFrame, channel: any RPCSocket) async throws {
        let requestID: String
        var replaceShell = false
        switch frame {
        case .retired: return
        case .ping:
            try await channel.send(JSONEncoder().encode(RPCControl("Pong")))
            return
        case .pong: awaitingPong = false; return
        case .reply(let id, let reply):
            finish(id, with: .success(reply))
            return
        case .receipt(let id, let response):
            if case .failure(let error) = response {
                if error == .operateDenied, let access {
                    observe(SessionAccess(canOperate: false, kind: access.kind, canReadFiles: access.canReadFiles))
                } else if error == .fileReadDenied, var limited = access {
                    limited.canReadFiles = false
                    observe(limited)
                } else if error == .gitDenied, var limited = access {
                    limited.canWriteGit = false
                    observe(limited)
                } else {
                    revokeIfNeeded(error, epoch)
                }
            }
            finish(id, with: response.map(RPCReply.sequence))
            if let terminalError { throw terminalError }
            return
        case .exit(_, let error): throw error ?? T3Error.network
        case .shell(let id, let values):
            requestID = id
            var next = shell
            for value in values {
                if case .snapshotRequired = value {
                    guard values.count == 1 else { throw T3Error.liveProtocol }
                    shellCaughtUp = false
                    phase = .connecting
                    queuePublication()
                    let fresh = try await session.shell()
                    try Task.checkCancellation()
                    next = fresh.snapshot
                    observe(fresh.access)
                    replaceShell = true
                } else {
                    try next.apply(value)
                    if case .synchronized = value { shellCaughtUp = true }
                }
            }
            shell = next
            if let currentID = opening?.id ?? timeline?.threadId,
               shell.thread(currentID)?.projectId != (opening?.projectId ?? timeline?.projectId) {
                opening = nil
                timeline = nil
                historyRequest = nil
                historyIssue = nil
                if let cancel = try routes.cancel(.thread) { try await channel.send(cancel) }
            }
        case .thread(let id, let values):
            requestID = id
            var next: ThreadTimeline
            if let opening {
                guard case .snapshot(let snapshot) = values.first,
                      snapshot.projection.thread.id == opening.id,
                      snapshot.projection.thread.projectId == opening.projectId else { throw T3Error.liveProtocol }
                next = ThreadTimeline(snapshot: snapshot, restoring: opening.saved)
                for value in values.dropFirst() { try next.apply(value) }
                self.opening = nil
            } else {
                guard let current = timeline else { throw T3Error.liveProtocol }
                next = current
                for value in values { try next.apply(value) }
            }
            if next.windowID != timeline?.windowID {
                historyRequest = nil
                historyIssue = nil
            }
            timeline = next
        }
        if shellCaughtUp && opening == nil && (timeline?.synchronized ?? true) {
            phase = .synchronized
            failures = 0
        } else { phase = .connecting }
        queuePublication()
        try Task.checkCancellation()
        try await channel.send(JSONEncoder().encode(RPCControl("Ack", requestID)))
        if replaceShell {
            if let cancel = try routes.cancel(.shell) { try await channel.send(cancel) }
            try await channel.send(routes.start(.shell, SubscribeShell(afterSequence: shell.snapshotSequence)))
        }
    }

    /// 历史 HTTP 在 actor 外等待，返回后基于此时的最新投影归并。
    public func loadEarlier(windowID: UUID, cursor: String, automatic: Bool) async {
        guard !Task.isCancelled, phase == .synchronized, historyRequest == nil, !automatic || historyIssue == nil,
              let request = timeline?.nextPage, request.window == windowID, request.cursor == cursor else { return }
        let connection = epoch
        historyRequest = request
        historyIssue = nil
        queuePublication()
        defer {
            if epoch == connection && historyRequest == request {
                historyRequest = nil
                queuePublication()
            }
        }
        do {
            let result = try await session.history(request)
            guard epoch == connection, historyRequest == request, !Task.isCancelled else { return }
            observe(result.access)
            try timeline?.prepend(result.page, for: request)
        } catch is CancellationError {
            return
        } catch {
            guard epoch == connection, historyRequest == request else { return }
            let problem = error as? T3Error ?? .invalidResponse
            switch problem {
            case .network, .server, .invalidResponse, .historyBoundary, .threadMismatch:
                historyIssue = problem
            default:
                terminalError = problem
                socket?.close()
            }
        }
    }

    private func queuePublication() {
        guard publishTask == nil else { return }
        publishTask = Task {
            do { try await Task.sleep(nanoseconds: 33_000_000) } catch { return }
            await publish()
        }
    }

    private func publish() async {
        publishTask = nil
        let update = LiveUpdate(phase: phase, access: access, shell: shell, timeline: timeline,
                                loadingHistory: historyRequest != nil, historyIssue: historyIssue,
                                selectionID: selectionID, openingThreadId: opening?.id)
        await sink?(update)
    }
}

extension LiveWorkspace: ReviewTransport {
    public func review(_ target: ReviewTarget) throws -> ReviewSession {
        _ = try selected(target.scope, target.windowID, epoch)
        try target.validate(shell, writing: false)
        return ReviewSession(target: target, epoch: epoch, transport: self)
    }

    func reviewRPC<R: ReviewRequest>(_ request: R, target: ReviewTarget, epoch: UUID) async throws -> R.Answer {
        _ = try selected(target.scope, target.windowID, epoch)
        let binding = request as? BindWorkspace
        try target.validate(shell, writing: R.permission == .git || binding != nil)
        let id = binding?.commandId ?? CommandID(UUID().uuidString)!
        let result = try await transmit(request, id: id, connection: epoch)
        _ = try selected(target.scope, target.windowID, epoch)
        if binding == nil { try target.validate(shell, writing: false) }
        guard let access, case .review(let value) = result, let answer = value as? R.Answer else {
            throw T3Error.invalidResponse
        }
        try R.permission.check(access)
        return answer
    }

    func reviewShell(target: ReviewTarget, epoch: UUID, writing: Bool) async throws -> ShellSnapshot {
        _ = try selected(target.scope, target.windowID, epoch)
        let result = try await checkedShell(epoch)
        _ = try selected(target.scope, target.windowID, epoch)
        try shell.apply(.snapshot(result))
        queuePublication()
        if writing {
            guard let access else { throw T3Error.network }
            try ReviewPermission.git.check(access)
        }
        return result
    }

    public func applyReview(_ plan: ReviewPlan) async throws -> ReviewResult {
        guard !changingRepository else { throw T3Error.interactionPending }
        changingRepository = true
        defer { changingRepository = false }
        let session = try review(plan.repository.target)
        return try await session.execute(plan)
    }
}

extension LiveWorkspace {
    private struct ReceiptWaiter {
        let completion: CheckedContinuation<RPCReply, Error>
        let sender: Task<Void, Never>
        let deadline: Task<Void, Never>
    }

    /// 只有显式操作才发送命令。重连循环只续订两个读流。
    public func dispatch(_ message: MessageDispatch, scope: DeliveryScope, windowID: UUID) async throws -> DispatchResult {
        guard message.threadId == scope.threadId else { throw T3Error.threadMismatch }
        guard submitting.insert(message.commandId).inserted else { throw T3Error.threadBusy }
        defer { submitting.remove(message.commandId) }
        let connection = epoch
        let originalRun = try selected(scope, windowID, connection).controls(in: shell).activeRunId
        let fresh = try await checkedSnapshot(scope, windowID, connection)
        let current = try selected(scope, windowID, connection)
        if fresh.confirmedUserMessageIDs.contains(message.messageId) || current.confirmedUserMessageIDs.contains(message.messageId) {
            return .confirmed
        }
        let liveControls = current.controls(in: shell)
        let freshControls = fresh.controls(in: shell)
        if message.dispatchMode.type == .queueAfterActive {
            guard message.deliveryIntent == nil, liveControls.canQueue, originalRun == liveControls.activeRunId,
                  freshControls.activeRunId == liveControls.activeRunId else { throw T3Error.runChanged }
        } else {
            guard liveControls.canStart, freshControls.canStart else { throw T3Error.threadBusy }
        }
        try access?.uploads.verify(message.attachments)
        guard case .sequence(let sequence) = try await transmit(message, id: message.commandId, connection: connection)
        else { throw T3Error.invalidResponse }
        return .submitted(sequence: sequence)
    }

    /// 主动核对时从在线首窗取新游标，避免跳过已经从缓存恢复的历史前缀。
    public func verify(_ id: MessageID, scope: DeliveryScope, windowID: UUID) async throws -> Bool {
        let connection = epoch
        var history = try await checkedSnapshot(scope, windowID, connection)
        while true {
            let current = try selected(scope, windowID, connection)
            if current.confirmedUserMessageIDs.contains(id) || history.confirmedUserMessageIDs.contains(id) { return true }
            guard let request = history.nextPage else { return false }
            do {
                let page = try await session.history(request)
                _ = try selected(scope, windowID, connection)
                observe(page.access)
                try history.prepend(page.page, for: request)
            } catch {
                revokeIfNeeded(error, connection)
                throw error
            }
        }
    }

    public func interrupt(runId: RunID, scope: DeliveryScope, windowID: UUID) async throws {
        let connection = epoch
        let fresh = try await checkedSnapshot(scope, windowID, connection)
        let current = try selected(scope, windowID, connection)
        guard current.controls(in: shell).activeRunId == runId, fresh.controls(in: shell).activeRunId == runId else {
            throw T3Error.runChanged
        }
        let command = RunInterrupt(commandId: CommandID(UUID().uuidString)!, threadId: scope.threadId, runId: runId)
        _ = try await transmit(command, id: command.commandId, connection: connection)
    }

    private func selected(_ scope: DeliveryScope, _ windowID: UUID, _ connection: UUID) throws -> ThreadTimeline {
        try Task.checkCancellation()
        guard epoch == connection, phase == .synchronized, socket != nil, terminalError == nil else { throw T3Error.network }
        guard scope == DeliveryScope(profile: session.profile, threadId: scope.threadId),
              let timeline, timeline.threadId == scope.threadId, timeline.windowID == windowID,
              timeline.synchronized else { throw T3Error.threadMismatch }
        return timeline
    }

    private func checkedSnapshot(_ scope: DeliveryScope, _ windowID: UUID, _ connection: UUID,
                                 detail: Bool = false) async throws -> ThreadTimeline {
        _ = try selected(scope, windowID, connection)
        guard let listing = shell.thread(scope.threadId) else { throw T3Error.threadUnavailable }
        do {
            // HTTP 重新核对来源、授权身份、权限和目标运行。等待期间实时订阅仍可推进。
            let result = try await detail ? session.detail(listing) : session.thread(listing)
            _ = try selected(scope, windowID, connection)
            observe(result.access)
            return ThreadTimeline(snapshot: result.snapshot)
        } catch {
            revokeIfNeeded(error, connection)
            throw error
        }
    }

    public func perform(_ command: InteractionCommand, scope: DeliveryScope, windowID: UUID) async throws {
        let connection = epoch
        let initial = try selected(scope, windowID, connection)
        guard command.threadId == scope.threadId else { throw T3Error.threadMismatch }
        guard access?.canOperate == true else { throw T3Error.operateDenied }
        guard interacting.insert(command.target).inserted else { throw T3Error.interactionPending }
        defer { interacting.remove(command.target) }
        guard initial.matches(command, in: shell) else { throw command.conflict }
        let fresh = try await interactionSnapshot([command.target], scope: scope, windowID: windowID, connection: connection)
        let current = try selected(scope, windowID, connection)
        guard current.matches(command, in: shell), fresh.matches(command, in: shell) else {
            timeline?.reconcileInteractions(from: fresh, targets: [command.target])
            queuePublication()
            throw command.conflict
        }
        if let groups = command.attachmentsByQuestionId {
            guard let limits = access?.uploads, limits.questions else { throw T3Error.attachmentUnsupported }
            for group in groups.values { try limits.verify(group) }
        }
        // 回执不关闭卡片，只有目标自身的权威事件或核对结果可以改变它。
        _ = try await transmit(command, id: command.commandId, connection: connection)
    }

    public func checkInteractions(_ targets: Set<InteractionID>, scope: DeliveryScope,
                                  windowID: UUID) async throws -> ThreadTimeline {
        let connection = epoch
        let fresh = try await interactionSnapshot(targets, scope: scope, windowID: windowID, connection: connection)
        let selectedTargets = targets.union(fresh.openInteractions)
        timeline?.reconcileInteractions(from: fresh, targets: selectedTargets)
        queuePublication()
        let current = try selected(scope, windowID, connection)
        guard targets.allSatisfy(fresh.containsInteraction), fresh.sequence >= current.sequence else {
            throw T3Error.interactionUnknown
        }
        return current
    }

    private func interactionSnapshot(_ targets: Set<InteractionID>, scope: DeliveryScope, windowID: UUID,
                                     connection: UUID) async throws -> ThreadTimeline {
        let first = try await checkedSnapshot(scope, windowID, connection)
        let truncated = targets.contains { !first.containsInteraction($0) }
        let missingRequest = shell.thread(scope.threadId)?.pendingRuntimeRequest != nil && first.pendingRequestCount == 0
        if truncated || missingRequest || first.missingInteractionDetails {
            return try await checkedSnapshot(scope, windowID, connection, detail: true)
        }
        return first
    }

    private func observe(_ current: SessionAccess) {
        // 同一条连接只可降权。重新签票并完成订阅后才重新启用写入口。
        guard var limited = access else { return }
        if limited.canOperate {
            limited = SessionAccess(canOperate: current.canOperate, kind: limited.kind,
                                    canReadFiles: limited.canReadFiles,
                                    canWriteGit: current.canOperate && current.canWriteGit && limited.canWriteGit,
                                    uploads: current.uploads)
        }
        limited.canReadFiles = limited.canReadFiles && current.canReadFiles
        if limited != access {
            access = limited
            queuePublication()
        }
    }

    private func revokeIfNeeded(_ error: Error, _ connection: UUID) {
        guard connection == epoch, let problem = error as? T3Error else { return }
        switch problem {
        case .sessionRevoked, .readDenied, .sessionChanged, .environmentChanged, .sessionExpired,
             .keychain, .redirect, .proofRejected, .unsupportedVersion:
            access = nil
            terminalError = problem
            socket?.close()
        default: break
        }
    }

    private func transmit<Command: RPCPayload>(_ command: Command, id: CommandID, connection: UUID) async throws -> RPCReply {
        try Task.checkCancellation()
        let readOnly = Command.method == ReadModelCatalog.method || Command.method == ReadAttachment.method
        guard let access else { throw T3Error.network }
        if let request = Command.self as? any ReviewRequest.Type {
            try request.permission.check(access)
        } else if !readOnly && !access.canOperate { throw T3Error.operateDenied }
        guard let socket, connection == epoch, phase == .synchronized, terminalError == nil else { throw T3Error.network }
        let frame = try routes.start(.command(id), command)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let sender = Task {
                    do {
                        try Task.checkCancellation()
                        try await socket.send(frame)
                    } catch {
                        if !Task.isCancelled { finish(id, with: .failure(.network)) }
                    }
                }
                let deadline = Task {
                    do { try await Task.sleep(nanoseconds: 20_000_000_000) } catch { return }
                    finish(id, with: .failure(.network))
                }
                awaitingReceipt[id] = ReceiptWaiter(completion: continuation, sender: sender, deadline: deadline)
            }
        } onCancel: {
            Task { await self.cancelCommand(id, connection: connection) }
        }
    }

    private func cancelCommand(_ id: CommandID, connection: UUID) {
        if connection == epoch { finish(id, with: .failure(.network)) }
    }

    private func finish(_ id: CommandID, with result: Result<RPCReply, T3Error>) {
        guard let waiter = awaitingReceipt.removeValue(forKey: id) else { return }
        routes.retire(id)
        waiter.deadline.cancel()
        waiter.sender.cancel()
        waiter.completion.resume(with: result.mapError { $0 as Error })
    }
}

extension LiveWorkspace {
    private func checkedShell(_ connection: UUID) async throws -> ShellSnapshot {
        do {
            let result = try await session.shell()
            try Task.checkCancellation()
            guard epoch == connection, phase == .synchronized, terminalError == nil else { throw T3Error.network }
            observe(result.access)
            return result.snapshot.snapshotSequence >= shell.snapshotSequence ? result.snapshot : shell
        } catch {
            revokeIfNeeded(error, connection)
            throw error
        }
    }

    public func models() async throws -> ModelCatalog {
        let connection = epoch
        let result = try await transmit(ReadModelCatalog(), id: CommandID(UUID().uuidString)!, connection: connection)
        guard connection == epoch, case .catalog(let catalog) = result else { throw T3Error.invalidResponse }
        return catalog
    }

    public func change(_ setting: ThreadSetting, scope: DeliveryScope, windowID: UUID) async throws {
        let connection = epoch
        _ = try selected(scope, windowID, connection)
        let fresh = try await checkedShell(connection)
        _ = try selected(scope, windowID, connection)
        guard let current = fresh.threads.first(where: { $0.id == scope.threadId }), !current.isSubagent,
              current.projectId == timeline?.projectId else { throw T3Error.threadUnavailable }
        let command = try SetThreadOption(setting, threadId: scope.threadId)
        _ = try await transmit(command, id: command.commandId, connection: connection)
        _ = try selected(scope, windowID, connection)
        // 增量可能先于回执送达。否则用权威快照核对，不能将客户端的选择当成已生效的配置。
        if let value = shell.thread(scope.threadId), setting.matches(value) { return }
        let confirmed = try await checkedShell(connection)
        _ = try selected(scope, windowID, connection)
        guard let value = confirmed.thread(scope.threadId), setting.matches(value) else { throw T3Error.commandRejected }
        try shell.apply(.snapshot(confirmed))
        queuePublication()
    }

    public func launch(_ command: ThreadLaunch, scope: DeliveryScope) async throws -> ShellSnapshot {
        guard scope == DeliveryScope(profile: session.profile, threadId: command.threadId),
              command.modelSelection.configured else { throw T3Error.threadMismatch }
        guard submitting.insert(command.commandId).inserted else { throw T3Error.threadBusy }
        defer { submitting.remove(command.commandId) }
        let connection = epoch
        var fresh = try await checkedShell(connection)
        if fresh.thread(command.threadId) == nil {
            guard fresh.projects.contains(where: { $0.id == command.projectId && $0.archivedAt == nil }) else {
                throw T3Error.threadUnavailable
            }
            try access?.uploads.verify(command.initialMessage.attachments)
            let reply = try await transmit(command, id: command.commandId, connection: connection)
            guard case .launched(let receipt) = reply, receipt.threadId == command.threadId,
                  receipt.projection.thread.id == command.threadId,
                  receipt.projection.thread.projectId == command.projectId else { throw T3Error.threadMismatch }
            fresh = try await checkedShell(connection)
        }
        // 既有 threadId 只核对，避免服务器已创建但退出回包丢失时再发一次。
        guard let listing = fresh.thread(command.threadId), listing.projectId == command.projectId,
              !listing.isSubagent else { throw T3Error.launchUnconfirmed }
        do {
            let result = try await session.thread(listing)
            guard connection == epoch else { throw T3Error.network }
            observe(result.access)
            var history = ThreadTimeline(snapshot: result.snapshot)
            while !history.confirmedUserMessageIDs.contains(command.initialMessage.messageId) {
                guard let page = history.nextPage else { throw T3Error.launchUnconfirmed }
                let response = try await session.history(page)
                guard connection == epoch else { throw T3Error.network }
                observe(response.access)
                try history.prepend(response.page, for: page)
            }
            return fresh.snapshotSequence >= shell.snapshotSequence ? fresh : shell
        } catch {
            revokeIfNeeded(error, connection)
            throw error
        }
    }

    #if canImport(Darwin)
    public func upload(_ file: URL, info: AttachmentUpload, forQuestion: Bool) async throws -> MessageDispatch.Attachment {
        let connection = epoch
        _ = try await checkedShell(connection)
        guard let access, access.canOperate, !forQuestion || access.uploads.questions else { throw T3Error.operateDenied }
        try access.uploads.validate(info)
        let response = try await transmit(info, id: CommandID(UUID().uuidString)!, connection: connection)
        guard case .ticket(let ticket) = response, epoch == connection else { throw T3Error.invalidResponse }
        let value = try await AttachmentTransfer.upload(file, info: info, ticket: ticket, base: session.profile.baseURL)
        guard connection == epoch, self.access?.canOperate == true else { throw T3Error.sessionChanged }
        return value
    }

    public func download(id: String, name: String, mimeType: String?) async throws -> URL {
        guard AttachmentTicket.validID(id) else { throw T3Error.attachmentExpired }
        let resource = ReadAttachment.Resource(attachmentId: id, fileName: name, mimeType: mimeType)
        return try await download(ReadAttachment(resource: resource))
    }

    public func download(_ source: ChatFileSource, scope: DeliveryScope) async throws -> URL {
        switch source {
        case .computer(let path): return try await download(path: path, scope: scope, inline: false)
        case .web(let url):
            guard ChatFileSource.isWebFile(url), scope == DeliveryScope(profile: session.profile, threadId: scope.threadId),
                  timeline?.threadId == scope.threadId else { throw T3Error.fileUnavailable }
            return try await AttachmentTransfer.download(url)
        }
    }

    public func download(path: String, scope: DeliveryScope, inline: Bool) async throws -> URL {
        guard scope == DeliveryScope(profile: session.profile, threadId: scope.threadId),
              timeline?.threadId == scope.threadId else { throw T3Error.threadMismatch }
        guard access?.canReadFiles == true else { throw T3Error.fileReadDenied }
        let request = try ReadThreadFile(threadId: scope.threadId, path: path, download: !inline)
        let file = try await download(request)
        guard timeline?.threadId == scope.threadId, access?.canReadFiles == true else {
            try? FileManager.default.removeItem(at: file)
            throw timeline?.threadId == scope.threadId ? T3Error.fileReadDenied : T3Error.threadMismatch
        }
        return file
    }

    private func download<Request: RPCPayload>(_ request: Request) async throws -> URL {
        let connection = epoch
        let reply = try await transmit(request, id: CommandID(UUID().uuidString)!, connection: connection)
        guard case .ticket(let ticket) = reply, epoch == connection else { throw T3Error.invalidResponse }
        let file = try await AttachmentTransfer.download(ticket, base: session.profile.baseURL)
        guard epoch == connection, access != nil else {
            try? FileManager.default.removeItem(at: file)
            throw T3Error.sessionChanged
        }
        return file
    }

    public func imageData(_ source: ChatImageSource, name: String?, mimeType: String?, scope: DeliveryScope) async throws -> Data {
        guard scope == DeliveryScope(profile: session.profile, threadId: scope.threadId) else { throw T3Error.sessionChanged }
        try Task.checkCancellation()
        let file: URL
        switch source {
        case .attachment(let id):
            guard AttachmentTicket.validID(id) else { throw T3Error.attachmentExpired }
            let resource = ReadAttachment.Resource(attachmentId: id, fileName: name ?? id, mimeType: mimeType, disposition: "inline")
            file = try await download(ReadAttachment(resource: resource))
        case .file(let path):
            file = try await download(path: path, scope: scope, inline: true)
        case .toolOutput(let item, let index):
            guard timeline?.threadId == scope.threadId, (0..<8).contains(index) else { throw T3Error.threadMismatch }
            let resource = ReadToolImage.Resource(threadId: scope.threadId, itemId: item, index: index)
            file = try await download(ReadToolImage(resource: resource))
        case .remote(let url):
            guard ["https", "http"].contains(url.scheme?.lowercased()), url.host != nil, url.user == nil,
                  url.password == nil else { throw T3Error.attachmentUnsupported }
            // 与签票下载共用无 Cookie、无认证头、拒绝跳转的传输层。
            file = try await AttachmentTransfer.download(url)
        case .embedded(let bytes): return bytes
        }
        defer { try? FileManager.default.removeItem(at: file) }
        try Task.checkCancellation()
        guard let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 0,
              size <= 32 * 1024 * 1024 else { throw T3Error.attachmentLimit }
        return try Data(contentsOf: file, options: .mappedIfSafe)
    }
    #endif
}
