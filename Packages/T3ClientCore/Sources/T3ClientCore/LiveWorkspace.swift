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
    private var terminalWatch: TerminalWatch?
    private var previewWatch: PreviewWatch?
    private var openingPreview = false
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

    /// 新子会话的链接可能比列表事件先到。只在原连接和阅读窗口内补取列表。
    public func refreshShell(for scope: DeliveryScope, windowID: UUID) async throws -> ShellSnapshot {
        let connection = epoch
        _ = try selected(scope, windowID, connection)
        let result = try await checkedShell(connection)
        _ = try selected(scope, windowID, connection)
        try shell.apply(.snapshot(result))
        queuePublication()
        return shell
    }

    /// 同一台电脑只更换线程订阅。省略 afterSequence 让服务器在这条流上给出首窗和同步标记。
    /// 先注销旧路由再发送 Interrupt，即使 A→B→A 的迟到包也不会进入新窗口。
    public func openThread(_ thread: ThreadListing, selectionID: UUID, restoring saved: TimelineSlice?) async throws {
        try Task.checkCancellation()
        guard let channel = socket, access != nil, terminalError == nil, shellCaughtUp,
              phase != .reconnecting else { throw T3Error.network }
        guard let listed = shell.thread(thread.id), listed.projectId == thread.projectId else {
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
        previewWatch?.stop(.threadMismatch)
        if let watch = terminalWatch { await stopWatching(watch.id, error: .threadMismatch) }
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
            previewWatch?.stop(terminalError ?? .network)
            previewWatch = nil
            terminalWatch?.render?.cancel()
            terminalWatch?.sink.finish(throwing: terminalError ?? T3Error.network)
            terminalWatch = nil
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
        for stream in [RPCStream.previewEvents, .terminalOutput, .terminalList, .thread, .shell] {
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
        if case .exit(_, let error?) = frame {
            revokeIfNeeded(error, epoch)
            if let terminalError { throw terminalError }
            limitTools(error)
        }
        let requestID: String
        var replaceShell = false
        switch frame {
        case .retired: return
        case .ping:
            try await channel.send(JSONEncoder().encode(RPCControl("Pong")))
            return
        case .pong: awaitingPong = false; return
        case .previews(let id, let events):
            do { try previewWatch?.receive(events, profile: session.profile) }
            catch { previewWatch?.stop(error as? T3Error ?? .previewGone) }
            try await channel.send(JSONEncoder().encode(RPCControl("Ack", id)))
            return
        case .exit(.previewEvents, let error):
            previewWatch?.stop(error ?? .previewGone)
            return
        case .terminals(let id, let values):
            try await consumeTerminals(id, metadata: values, channel: channel)
            return
        case .output(let id, let values):
            try await consumeTerminals(id, output: values, channel: channel)
            return
        case .exit(let stream, let error) where stream == .terminalList || stream == .terminalOutput:
            let failure = error ?? T3Error.terminalChanged
            if let watch = terminalWatch {
                if stream == .terminalList { await stopWatching(watch.id, error: failure) }
                else { await endOutput(watch, error: failure) }
            }
            return
        case .reply(let id, let reply):
            finish(id, with: .success(reply))
            return
        case .receipt(let id, let response):
            if case .failure(let error) = response {
                limitTools(error)
                if error == .operateDenied, var limited = access {
                    limited.canOperate = false
                    observe(limited)
                } else if error == .fileReadDenied, var limited = access {
                    limited.canReadFiles = false
                    observe(limited)
                    await publish()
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
        try await auxiliary(request, target: target, epoch: epoch)
    }

    private func auxiliary<R: AuxiliaryRequest>(_ request: R, target: ReviewTarget, epoch: UUID) async throws -> R.Answer {
        _ = try selected(target.scope, target.windowID, epoch)
        let binding = request as? BindWorkspace
        try target.validate(shell, writing: R.permission == .git || binding != nil)
        let id = binding?.commandId ?? CommandID(UUID().uuidString)!
        let result = try await transmit(request, id: id, connection: epoch)
        _ = try selected(target.scope, target.windowID, epoch)
        if binding == nil { try target.validate(shell, writing: false) }
        guard let access, case .auxiliary(let value) = result, let answer = value as? R.Answer else {
            throw T3Error.invalidResponse
        }
        try R.permission.check(access)
        return answer
    }

    func reviewShell(target: ReviewTarget, epoch: UUID, writing: Bool) async throws -> ShellSnapshot {
        guard self.epoch == epoch else { throw T3Error.network }
        let result = try await refreshShell(for: target.scope, windowID: target.windowID)
        if writing {
            guard let access else { throw T3Error.network }
            try RPCPermission.git.check(access)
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
        guard current.acceptsVerification(fresh.sequence, for: command.target),
              current.matches(command, in: shell), fresh.matches(command, in: shell) else {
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
        guard targets.allSatisfy(fresh.containsInteraction), fresh.sequence >= current.sequence,
              targets.allSatisfy({ current.acceptsVerification(fresh.sequence, for: $0) }) else {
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

    /// 后台通知读取其他会话时也必须使用当前实时连接的权限和代次。
    public func notificationThread(_ thread: ThreadListing) async throws -> (snapshot: ThreadBoundedSnapshot, access: SessionAccess) {
        let connection = epoch
        guard phase == .synchronized, terminalError == nil, let request = thread.pendingRuntimeRequest,
              shell.thread(thread.id)?.pendingRuntimeRequest == request else { throw T3Error.requestChanged }
        do {
            let result = try await session.thread(thread)
            guard connection == epoch, phase == .synchronized, terminalError == nil else { throw T3Error.network }
            observe(result.access)
            guard let access, shell.thread(thread.id)?.pendingRuntimeRequest == request else { throw T3Error.requestChanged }
            return (result.snapshot, access)
        } catch {
            revokeIfNeeded(error, connection)
            throw error
        }
    }

    private func observe(_ current: SessionAccess) {
        // 同一条连接只可降权。重新签票并完成订阅后才重新启用写入口。
        guard var limited = access else { return }
        if limited.canOperate {
            limited.canOperate = current.canOperate
            limited.canWriteGit = current.canOperate && current.canWriteGit && limited.canWriteGit
            limited.uploads = current.canOperate ? current.uploads : UploadLimits()
        }
        limited.canReadFiles = limited.canReadFiles && current.canReadFiles
        limited.canReadTerminal = limited.canReadTerminal && current.canReadTerminal
        limited.canOperateTerminal = limited.canOperateTerminal && current.canOperateTerminal && limited.canReadTerminal
        limited.canOperatePreview = limited.canOperatePreview && current.canOperatePreview
        limited.serverBrowser = limited.serverBrowser && current.serverBrowser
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
            for id in Array(awaitingReceipt.keys) { finish(id, with: .failure(problem)) }
            socket?.close()
        default: break
        }
    }

    private func transmit<Command: RPCPayload>(_ command: Command, id: CommandID, connection: UUID) async throws -> RPCReply {
        try Task.checkCancellation()
        let readOnly = Command.method == ReadModelCatalog.method || Command.method == ReadAttachment.method
        guard let access else { throw T3Error.network }
        if let request = Command.self as? any AuxiliaryRequest.Type {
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
    private func limitTools(_ error: T3Error) {
        guard var limited = access else { return }
        switch error {
        case .terminalReadDenied: limited.canReadTerminal = false
        case .terminalOperateDenied: limited.canOperateTerminal = false
        case .previewDenied: limited.canOperatePreview = false
        default: return
        }
        observe(limited)
    }

    @discardableResult
    public func verifyTools(_ target: ReviewTarget) async throws -> SessionAccess {
        let connection = epoch
        _ = try selected(target.scope, target.windowID, connection)
        do {
            let current = try await session.currentAccess()
            _ = try selected(target.scope, target.windowID, connection)
            try target.validate(shell, writing: false)
            observe(current)
            guard let access else { throw T3Error.sessionExpired }
            return access
        } catch {
            revokeIfNeeded(error, connection)
            throw error
        }
    }

    public func terminals(_ target: ReviewTarget, preferred: String?) async throws -> AsyncThrowingStream<TerminalScreen, Error> {
        guard try await verifyTools(target).canReadTerminal else { throw T3Error.terminalReadDenied }
        let connection = epoch
        if let old = terminalWatch { await stopWatching(old.id, error: .threadMismatch) }
        _ = try selected(target.scope, target.windowID, connection)
        guard let socket, terminalWatch == nil, access?.canReadTerminal == true else { throw T3Error.network }
        let (stream, sink) = TerminalWatch.Updates.makeStream(bufferingPolicy: .bufferingNewest(1))
        let watch = TerminalWatch(target: target, preferred: preferred, sink: sink)
        terminalWatch = watch
        sink.onTermination = { [weak self, id = watch.id] _ in Task { await self?.stopWatching(id) } }
        do {
            try await socket.send(routes.start(.terminalList, TerminalList()))
            try Task.checkCancellation()
            return stream
        } catch {
            await stopWatching(watch.id)
            throw error
        }
    }

    public func endTerminal(_ subscription: UUID) async {
        await stopWatching(subscription)
    }

    private func stopWatching(_ id: UUID, error: T3Error? = nil) async {
        guard let watch = terminalWatch, watch.id == id else { return }
        terminalWatch = nil
        watch.render?.cancel()
        watch.sink.finish(throwing: error)
        let output = try? routes.cancel(.terminalOutput)
        let metadata = try? routes.cancel(.terminalList)
        guard let socket else { return }
        for frame in [output, metadata].compactMap({ $0 }) { try? await socket.send(frame) }
    }

    private func endOutput(_ watch: TerminalWatch, error: T3Error) async {
        guard terminalWatch === watch else { return }
        watch.select(nil, interacting: false)
        watch.issue = error
        watch.publish()
        if let cancel = try? routes.cancel(.terminalOutput) { try? await socket?.send(cancel) }
    }

    private func activeWatch(_ id: UUID, operating: Bool) throws -> TerminalWatch {
        guard let watch = terminalWatch, watch.id == id else { throw T3Error.terminalChanged }
        _ = try selected(watch.target.scope, watch.target.windowID, epoch)
        try watch.target.validate(shell, writing: false)
        guard let access, access.canReadTerminal else { throw T3Error.terminalReadDenied }
        if operating { try RPCPermission.terminal.check(access) }
        return watch
    }

    private func consumeTerminals(_ id: String, metadata: [TerminalMetadata]? = nil,
                                  output: [TerminalEvent]? = nil, channel: any RPCSocket) async throws {
        guard let watch = terminalWatch else { return }
        do {
            _ = try activeWatch(watch.id, operating: output != nil && watch.interactive)
            if let metadata {
                let initial = metadata.contains { $0.type == "snapshot" }
                var changed = false
                for event in metadata {
                    try event.apply(to: &watch.items, thread: watch.target.scope.threadId)
                    if watch.selected != nil && !watch.selectionValid { changed = true }
                }
                if changed {
                    await endOutput(watch, error: .terminalChanged)
                } else if watch.selected == nil, initial, let item = watch.items.first(where: { $0.id == watch.preferred }) ??
                            watch.items.first(where: { $0.status == .running }) ?? watch.items.first {
                    try await subscribeOutput(watch, item: item, grid: nil)
                }
            }
            if let output { for event in output { try watch.apply(event) } }
            if watch.render == nil, terminalWatch === watch {
                watch.render = Task { [weak watch] in
                    do { try await Task.sleep(nanoseconds: 50_000_000) } catch { return }
                    watch?.publish()
                }
            }
            try await channel.send(JSONEncoder().encode(RPCControl("Ack", id)))
        } catch {
            let failure = error as? T3Error ?? .network
            if output != nil { await endOutput(watch, error: failure) }
            else { await stopWatching(watch.id, error: failure) }
        }
    }

    private func subscribeOutput(_ watch: TerminalWatch, item: TerminalItem, grid: TerminalGrid?) async throws {
        guard let socket, terminalWatch === watch, item.threadId == watch.target.scope.threadId else { throw T3Error.terminalChanged }
        if grid != nil, !watch.items.contains(where: { item.sameProcess(as: $0) }) { throw T3Error.terminalChanged }
        let cancel = try routes.cancel(.terminalOutput)
        watch.select(item.id, interacting: grid != nil)
        watch.publish()
        if let cancel { try await socket.send(cancel) }
        guard terminalWatch === watch, watch.selected == item.id, watch.interactive == (grid != nil),
              routes[.terminalOutput] == nil else { return }
        _ = try activeWatch(watch.id, operating: grid != nil)
        if let grid {
            let request = AttachTerminal(threadId: item.threadId, terminalId: item.id, cols: grid.cols, rows: grid.rows)
            try await socket.send(routes.start(.terminalOutput, request))
        } else {
            let request = ObserveTerminal(threadId: item.threadId, terminalId: item.id)
            try await socket.send(routes.start(.terminalOutput, request))
        }
    }

    public func selectTerminal(_ id: String, subscription: UUID, grid: TerminalGrid?, expected: TerminalItem? = nil) async throws {
        let watch = try activeWatch(subscription, operating: grid != nil)
        guard let before = watch.items.first(where: { $0.id == id }) else { throw T3Error.terminalChanged }
        if grid != nil, let expected, !before.sameProcess(as: expected) { throw T3Error.terminalChanged }
        if grid != nil { try await verifyTools(watch.target) }
        _ = try activeWatch(subscription, operating: grid != nil)
        guard let item = watch.items.first(where: { $0.id == id }),
              grid == nil || item.sameProcess(as: before) else {
            throw T3Error.terminalChanged
        }
        try await subscribeOutput(watch, item: item, grid: grid)
    }

    public func createTerminal(subscription: UUID, grid: TerminalGrid) async throws {
        let watch = try activeWatch(subscription, operating: true)
        guard !watch.creating else { throw T3Error.interactionPending }
        watch.creating = true
        defer { watch.creating = false }
        let target = watch.target
        let connection = epoch
        let fresh = try await checkedShell(connection)
        try target.validate(fresh, writing: false)
        _ = try activeWatch(subscription, operating: true)
        let request = OpenTerminal(threadId: target.scope.threadId, terminalId: "term-" + UUID().uuidString,
                                   cwd: target.cwd, worktreePath: target.worktreePath, cols: grid.cols, rows: grid.rows)
        let opened: TerminalSnapshot
        do { opened = try await auxiliary(request, target: target, epoch: connection) }
        catch T3Error.network { throw T3Error.terminalUnconfirmed }
        _ = try activeWatch(subscription, operating: true)
        guard opened.threadId == request.threadId, opened.terminalId == request.terminalId,
              ReviewLocation.same(opened.cwd, target.cwd), ReviewLocation.same(opened.worktreePath, target.worktreePath)
        else { throw T3Error.terminalUnconfirmed }
        let item = TerminalItem(threadId: request.threadId, terminalId: request.terminalId, label: "新终端", cwd: target.cwd,
                                status: opened.status, pid: opened.pid, worktreePath: target.worktreePath)
        if !watch.items.contains(where: { $0.id == item.id }) { watch.items.append(item) }
        try await subscribeOutput(watch, item: item, grid: opened.status == .running ? grid : nil)
    }

    public func writeTerminal(_ input: String, subscription: UUID, process: UUID) async throws {
        let watch = try activeWatch(subscription, operating: true)
        guard !watch.writing else { throw T3Error.interactionPending }
        guard watch.process == process, let id = watch.selected, let pid = watch.pid else { throw T3Error.terminalChanged }
        let request = try WriteTerminal(thread: watch.target.scope.threadId, id: id, pid: pid, input: input)
        watch.writing = true
        defer { watch.writing = false }
        do { _ = try await auxiliary(request, target: watch.target, epoch: epoch) }
        catch T3Error.network { throw T3Error.terminalUnconfirmed }
        guard terminalWatch === watch, watch.process == process else { throw T3Error.terminalUnconfirmed }
    }

    public func resizeTerminal(_ grid: TerminalGrid, subscription: UUID, process: UUID) async throws {
        let watch = try activeWatch(subscription, operating: true)
        guard watch.process == process, let id = watch.selected else { throw T3Error.terminalChanged }
        let request = ResizeTerminal(threadId: watch.target.scope.threadId, terminalId: id, cols: grid.cols, rows: grid.rows)
        _ = try await auxiliary(request, target: watch.target, epoch: epoch)
    }
}

extension LiveWorkspace {
    public func previewTabs(_ target: ReviewTarget) async throws -> [PreviewTab] {
        guard try await verifyTools(target).serverBrowser else { throw T3Error.previewUnavailable }
        let result = try await auxiliary(PreviewList(threadId: target.scope.threadId), target: target, epoch: epoch)
        return result.sessions.compactMap { try? $0.tab(for: target, profile: session.profile) }
    }

    public func openPreview(_ target: ReviewTarget, site: PreviewSite) async throws -> PreviewTab {
        guard !openingPreview else { throw T3Error.interactionPending }
        openingPreview = true
        defer { openingPreview = false }
        let current = try await verifyTools(target)
        guard current.serverBrowser else { throw T3Error.previewUnavailable }
        try RPCPermission.preview.check(current)
        guard site.server, site.url.host == "localhost", PreviewSite.port(site.url) != PreviewSite.port(session.profile.baseURL)
        else { throw T3Error.previewOrigin }
        let request = PreviewOpen(threadId: target.scope.threadId, url: site.url)
        let result = try await auxiliary(request, target: target, epoch: epoch)
        guard result.profileId == request.profileId else { throw T3Error.previewUnavailable }
        let tab = try result.tab(for: target, profile: session.profile)
        guard tab.origin == site.origin else { throw T3Error.previewOrigin }
        return tab
    }

    #if canImport(Darwin)
    public func watchPreview(_ tab: PreviewTab, receive: @escaping @MainActor @Sendable (Data) -> Bool) async throws {
        try await streamPreview(tab, connect: { NativeSocket(url: $0.url) }, receive: receive)
    }
    #endif

    // 先订阅再取列表，在首帧前合并这段时间内电脑端的导航，防止标签已关闭或已跨源。
    func streamPreview(_ tab: PreviewTab, connect: @Sendable (PreviewUpgrade) throws -> any PreviewSocket,
                       receive: @escaping @MainActor @Sendable (Data) -> Bool) async throws {
        let target = tab.target
        let connection = epoch
        _ = try selected(target.scope, target.windowID, connection)
        guard let socket, access?.serverBrowser == true else { throw T3Error.previewUnavailable }
        if let old = previewWatch { await stopPreview(old) }
        _ = try selected(target.scope, target.windowID, connection)
        guard previewWatch == nil else { throw T3Error.previewGone }
        let watch = PreviewWatch(tab)
        previewWatch = watch
        do {
            try await socket.send(routes.start(.previewEvents, SubscribePreviews()))
            let result = try await auxiliary(PreviewList(threadId: target.scope.threadId), target: target, epoch: connection)
            guard let snapshot = result.sessions.first(where: { $0.tabId == tab.id && $0.threadId == target.scope.threadId })
            else { throw T3Error.previewGone }
            let latest = try snapshot.tab(for: target, profile: session.profile)
            guard latest.origin == tab.origin else { throw T3Error.previewOrigin }
            guard !latest.failed else { throw T3Error.previewLoad }
            watch.navigation = PreviewNavigation(tab: tab, epoch: result.serverEpoch, revision: result.revision)
            try watch.receive(watch.pending, profile: session.profile)
            watch.pending.removeAll()
            if let failure = watch.failure { throw failure }
            let (upgrade, current) = try await session.previewUpgrade(tab)
            _ = try selected(target.scope, target.windowID, connection)
            observe(current)
            if let failure = watch.failure { throw failure }
            let media = try connect(upgrade)
            watch.channel = media
            try await withTaskCancellationHandler {
                while true {
                    let image = try await media.nextImage()
                    _ = try selected(target.scope, target.windowID, connection)
                    try target.validate(shell, writing: false)
                    if let failure = watch.failure { throw failure }
                    guard await receive(image) else { throw T3Error.previewLoad }
                }
            } onCancel: { media.close() }
        } catch {
            revokeIfNeeded(error, connection)
            let problem = watch.failure ?? (error as? T3Error) ?? .network
            await stopPreview(watch)
            throw problem
        }
    }

    private func stopPreview(_ watch: PreviewWatch) async {
        guard previewWatch === watch else { return }
        previewWatch = nil
        watch.stop(.previewGone)
        if let cancel = try? routes.cancel(.previewEvents) { try? await socket?.send(cancel) }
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
            guard let access, access.canOperate else { throw T3Error.operateDenied }
            try access.uploads.verify(command.initialMessage.attachments)
            do {
                let reply = try await transmit(command, id: command.commandId, connection: connection)
                guard case .launched(let receipt) = reply, receipt.threadId == command.threadId,
                      receipt.projection.thread.id == command.threadId,
                      receipt.projection.thread.projectId == command.projectId else { throw T3Error.threadMismatch }
            } catch T3Error.launchUnconfirmed {
                // 仍用最初的 ID 核对，若投影还不可见则留待用户再次核对。
            }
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
