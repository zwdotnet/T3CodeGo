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
}

public actor LiveWorkspace {
    private let session: EnvironmentSession
    private let connect: @Sendable (SocketUpgrade) throws -> any RPCSocket
    private var shell: ShellSnapshot
    private var timeline: ThreadTimeline?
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
        retryDelay?.cancel()
        socket?.close()
    }

    private func refreshSnapshots() async throws {
        let fresh = try await session.shell()
        var replacement: ThreadTimeline?
        if let timeline, let listing = fresh.snapshot.thread(timeline.threadId) {
            let bounded = try await session.thread(listing)
            replacement = ThreadTimeline(snapshot: bounded.snapshot)
        }
        try Task.checkCancellation()
        shell = fresh.snapshot
        timeline = replacement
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
                    access = fresh.access
                    replaceShell = true
                } else {
                    try next.apply(value)
                    if case .synchronized = value { shellCaughtUp = true }
                }
            }
            shell = next
            if let current = timeline, shell.thread(current.threadId)?.projectId != current.projectId {
                timeline = nil
                historyRequest = nil
                historyIssue = nil
                if let cancel = try routes.cancel(.thread) { try await channel.send(cancel) }
            }
        case .thread(let id, let values):
            requestID = id
            guard var next = timeline else { throw T3Error.liveProtocol }
            for value in values { try next.apply(value) }
            if next.windowID != timeline?.windowID {
                historyRequest = nil
                historyIssue = nil
            }
            timeline = next
        }
        if shellCaughtUp && (timeline?.synchronized ?? true) {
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
            let page = try await session.history(request)
            guard epoch == connection, historyRequest == request, !Task.isCancelled else { return }
            try timeline?.prepend(page, for: request)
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
                                loadingHistory: historyRequest != nil, historyIssue: historyIssue)
        await sink?(update)
    }
}
