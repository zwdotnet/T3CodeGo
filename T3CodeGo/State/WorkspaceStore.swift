import AgentAppCore
import Foundation
import ImageIO
import Network
import SwiftUI
import T3ClientCore

@MainActor
final class WorkspaceStore: ObservableObject {
    @Published private(set) var directory = ConnectionDirectory()
    @Published private(set) var workspace: CachedWorkspace?
    private(set) var window: ReadingWindow? {
        willSet {
            // 位置变化只记入缓存，滚动经过每一行时不重画侧栏和整份聊天记录。
            if window?.windowID != newValue?.windowID || window?.slice.sequence != newValue?.slice.sequence ||
                window?.interactionRevision != newValue?.interactionRevision || window?.historyCursor != newValue?.historyCursor {
                objectWillChange.send()
            }
        }
        didSet {
            guard oldValue?.threadId != window?.threadId else { return }
            let address = active.flatMap { host in window.map { DeliveryScope(profile: host, threadId: $0.threadId) } }
            composer.select(address)
            interactions.select(address)
        }
    }
    @Published private(set) var access: SessionAccess? {
        didSet {
            if let active, let access {
                UserDefaults.standard.set(access.canReadFiles, forKey: "files.allowed." + active.id.uuidString)
            }
        }
    }
    var fileAccessDenied: Bool {
        guard let active else { return true }
        return !(access?.canReadFiles ?? UserDefaults.standard.bool(forKey: "files.allowed." + active.id.uuidString))
    }
    @Published private(set) var issue: T3Error?
    @Published private(set) var changingConnection = false
    @Published private(set) var loading = false
    @Published private(set) var cachedWindow = false
    @Published private(set) var offline = false
    @Published private(set) var saveFailed = false
    @Published private(set) var livePhase: LiveUpdate.Phase?
    @Published private(set) var loadingHistory = false
    @Published private(set) var historyIssue: T3Error?

    @Published private(set) var restored = false
    @Published private(set) var catalog: ModelCatalog?
    @Published private(set) var modelIssue: T3Error?
    @Published private(set) var loadingModels = false
    @Published private(set) var contextUsage: ContextUsage?
    private var modelTask: Task<Void, Never>?
    let delivery: DeliveryStore
    let service: T3Service
    let composer: ComposerStore
    let interactions = InteractionStore()
    private let vault = KeychainCredentialVault()
    private let connections: ConnectionStorage
    private let cache: ReadingCache
    private let monitor = NWPathMonitor()
    private var session: EnvironmentSession?
    private var loadTask: Task<Void, Never>?
    private var live: LiveWorkspace?
    private var liveSelection: UUID?
    private var recentWindows: [DeliveryScope: ReadingWindow] = [:]
    private var memoryCacheOrder: [DeliveryScope] = []
    private var prefetch: (scope: DeliveryScope, task: Task<ReadingWindow?, Never>)?
    private var liveTask: Task<Void, Never>?
    private var historyTask: Task<Void, Never>?
    private var checkpointTimer: Task<Void, Never>?
    private var checkpointWrite: Task<Void, Never>?
    private var shellChanged = false
    private var windowChanged = false
    private var generation = UUID()
    private var restoreSelection = false
    private var started = false
    @Published private(set) var suspended = false
    private var pendingDecision: WorkspaceNotifications.Decision?
    private var networkWasDown = false

    var active: ConnectionProfile? { directory.active }
    var canCreateThread: Bool {
        access?.canOperate == true && livePhase == .synchronized && !offline && !changingConnection && !suspended
    }
    var parentThread: ThreadListing? {
        guard let active, let thread, let parent = thread.parentID(in: active.environmentId),
              parent != thread.id else { return nil }
        return workspace?.snapshot.thread(parent)
    }
    var canLoadHistory: Bool { livePhase == .synchronized && !offline && !loadingHistory }
    var reviewTarget: ReviewTarget? {
        guard livePhase == .synchronized, !offline, !suspended, !changingConnection,
              let active, let thread, let project, let window, window.threadId == thread.id,
              project.id == thread.projectId else { return nil }
        return ReviewTarget(profile: active, windowID: window.windowID, project: project, thread: thread)
    }

    func toolConnection(_ target: ReviewTarget) throws -> LiveWorkspace {
        guard reviewTarget == target, let live else { throw T3Error.threadMismatch }
        return live
    }

    func endTerminal(_ subscription: UUID, target: ReviewTarget) async {
        guard reviewTarget == target else { return }
        await live?.endTerminal(subscription)
    }

    func openReview(_ target: ReviewTarget) async throws -> ReviewSession {
        guard reviewTarget == target, let live else { throw T3Error.reviewChanged }
        #if DEBUG && targetEnvironment(simulator)
        if session == nil, SimulatorCapture.requested == .review { return ReviewSample.session(target) }
        #endif
        let client = try await live.review(target)
        guard reviewTarget == target else { throw T3Error.reviewChanged }
        return client
    }

    func applyReview(_ plan: ReviewPlan) async throws -> ReviewResult {
        guard let live, canCreateThread, access?.canWriteGit == true else { throw T3Error.gitDenied }
        return try await live.applyReview(plan)
    }
    var thread: ThreadListing? {
        guard let workspace, let id = workspace.threadId else { return nil }
        return workspace.snapshot.thread(id)
    }
    var project: ProjectSummary? {
        guard let workspace else { return nil }
        return workspace.snapshot.projects.first { $0.id == workspace.projectId }
    }

    func markRead(_ listing: ThreadListing, connection: UUID) {
        guard connection == active?.id, !changingConnection, !suspended, !cachedWindow,
              window?.threadId == listing.id, thread == listing, case .completed? = workspace?.attention(for: listing) else { return }
        workspace?.markRead(listing)
        if WorkspaceNotifications.shared.enabled {
            NotificationActionManager.shared.clearCompletionNotification(serverId: connection.uuidString, sessionId: listing.id.rawValue)
        }
        shellChanged = true
        writeCheckpoint()
    }

    init(database: LocalCacheDatabase, service: T3Service = T3Service(), delivery: DeliveryStore = DeliveryStore(),
         directory: URL? = nil) {
        self.service = service
        self.delivery = delivery
        composer = ComposerStore(storage: delivery)
        connections = ConnectionStorage(vault: vault, database: database, directory: directory)
        cache = ReadingCache(database: database, directory: directory)
    }

    #if DEBUG && targetEnvironment(simulator)
    private var samples: [ThreadID: LiveUpdate] = [:]
    private var sampleUploads = 0

    func showCapture(_ profile: ConnectionProfile?, update: LiveUpdate?, models: ModelCatalog? = nil,
                     alternatives: [LiveUpdate] = []) {
        restored = true
        catalog = models
        started = true
        guard let profile, let update, let timeline = update.timeline else { return }
        samples[timeline.threadId] = update
        for alternate in alternatives {
            if let other = alternate.timeline { samples[other.threadId] = alternate }
        }
        directory = ConnectionDirectory(profiles: [profile], selected: profile.id)
        workspace = CachedWorkspace(snapshot: update.shell, projectId: timeline.projectId, threadId: timeline.threadId)
        let isolated = EnvironmentSession(profile: profile, vault: vault, service: service)
        live = LiveWorkspace(session: isolated, shell: update.shell, timeline: timeline)
        receive(update)
    }
    #endif

    func start() async {
        guard !started else { return }
        started = true
        monitor.pathUpdateHandler = { [weak self] path in
            let down = path.status != .satisfied
            Task { @MainActor in self?.networkChanged(down: down) }
        }
        monitor.start(queue: DispatchQueue(label: "dev.t3codego.reachability"))
        await restore()
        restored = true
    }

    private func networkChanged(down: Bool) {
        let restored = networkWasDown && !down
        networkWasDown = down
        if down {
            pendingDecision = nil
            if suspended { finishBackground() }
        }
        guard active != nil, !changingConnection, !suspended else { return }
        if down {
            composer.disconnect(offline: true)
            interactions.disconnect()
            offline = true
            access = nil
            cachedWindow = window != nil
            historyTask?.cancel()
            historyTask = nil
            loadingHistory = false
            writeCheckpoint()
        } else if restored {
            if let live {
                Task { await live.networkRestored() }
            } else {
                refresh()
            }
        }
    }

    private var hasBackgroundWork: Bool {
        composer.sending != nil || composer.committing || composer.feedback.sendingSince != nil ||
            composer.feedback.awaitingRunSince != nil || composer.interruptible != nil ||
            workspace?.snapshot.threads.contains { !$0.isSubagent && ($0.isExecuting || $0.waitingForInput) } == true
    }

    func suspend() {
        guard !suspended else { return }
        suspended = true
        pendingDecision = nil
        _ = WorkspaceNotifications.shared.takeDestination()
        writeCheckpoint()
        if WorkspaceNotifications.shared.enabled, livePhase == .synchronized, hasBackgroundWork, !networkWasDown,
           NotificationActionManager.shared.beginBackgroundGraceTask(reason: "AgentStreaming", onExpiration: { [weak self] in
               self?.finishBackground()
           }) { return }
        finishBackground()
    }

    private func finishBackground() {
        guard suspended else { return }
        cancelLoad()
        access = nil
        WorkspaceNotifications.shared.endBackground()
    }

    func resume() {
        guard suspended else { return }
        WorkspaceNotifications.shared.endBackground()
        suspended = false
        refresh()
    }

    func restore() async {
        do { try await changeConnection { try await self.connections.restore() } }
        catch { issue = error as? T3Error ?? .storage }
    }

    func select(_ id: UUID) async {
        guard id != active?.id else { return }
        do { try await changeConnection { try await self.connections.select(id) } }
        catch { issue = error as? T3Error ?? .storage }
    }

    func install(_ authorization: AuthorizedConnection, replacing id: UUID?) async throws {
        try await changeConnection { try await self.connections.install(authorization, replacing: id) }
    }

    func remove(_ id: UUID) async {
        do { try await changeConnection { try await self.connections.remove(id) } }
        catch { issue = error as? T3Error ?? .storage }
    }

    private func changeConnection(_ operation: () async throws -> ConnectionDirectory) async throws {
        guard !changingConnection else { throw CancellationError() }
        changingConnection = true
        if active != nil { WorkspaceNotifications.shared.reset() }
        cancelLoad()
        clearMemoryCache()
        await session?.close()
        session = nil
        // 等待已经进入缓存 actor 的写入结束，以免在移除目录后重新写出旧连接。
        await checkpointWrite?.value
        await cache.flush()
        do {
            directory = try await operation()
        } catch {
            changingConnection = false
            if let active {
                session = EnvironmentSession(profile: active, vault: vault, service: service)
                refresh()
            }
            throw error
        }
        workspace = nil
        window = nil
        access = nil
        issue = nil
        saveFailed = false
        offline = false
        cachedWindow = false
        restoreSelection = true
        changingConnection = false
        guard let active else { return }
        session = EnvironmentSession(profile: active, vault: vault, service: service)
        refresh()
    }

    func refresh() {
        guard active != nil, !changingConnection else { return }
        load(refreshShell: true, resetHistory: needsNewBoundary)
    }

    // HermesGo ChatTimelineStore 的 16 会话热缓存。仅在同一代授权内使用。
    private func clearMemoryCache() {
        prefetch?.task.cancel()
        prefetch = nil
        recentWindows.removeAll()
        memoryCacheOrder.removeAll()
    }

    private func rememberWindow() {
        guard let active, let window else { return }
        let key = DeliveryScope(profile: active, threadId: window.threadId)
        recentWindows[key] = window
        memoryCacheOrder.removeAll { $0 == key }
        memoryCacheOrder.append(key)
        while memoryCacheOrder.count > 16 {
            recentWindows[memoryCacheOrder.removeFirst()] = nil
        }
    }

    /// 点选时与收抽屉动画并行预读，不提前切换当前显示的会话。
    func prepareToOpen(_ listing: ThreadListing) {
        guard let active, !changingConnection, window?.threadId != listing.id, !listing.isSubagent else { return }
        let key = DeliveryScope(profile: active, threadId: listing.id)
        if prefetch?.scope == key || recentWindows[key] != nil { return }
        prefetch?.task.cancel()
        prefetch = (key, Task { [cache] in
            guard !Task.isCancelled else { return nil }
            return await cache.window(for: listing, connection: key.connectionId)
        })
    }

    func openThreadLink(_ url: URL, from origin: DeliveryScope) async throws {
        try Task.checkCancellation()
        guard let active, let window, let current = workspace, !changingConnection, !suspended,
              origin == DeliveryScope(profile: active, threadId: window.threadId),
              current.threadId == origin.threadId else { throw CancellationError() }
        let link = try ThreadLink(url, environment: active.environmentId)
        if let target = link.resolve(in: current.snapshot) {
            open(target)
            return
        }

        guard !offline, let live, livePhase == .synchronized else { throw T3Error.network }
        let request = generation
        let fresh = try await live.refreshShell(for: origin, windowID: window.windowID)
        try check(request)
        guard !suspended, !offline, self.window?.windowID == window.windowID, let latest = workspace,
              latest.threadId == origin.threadId else { throw CancellationError() }
        let snapshot = latest.snapshot.snapshotSequence > fresh.snapshotSequence ? latest.snapshot : fresh
        guard let target = link.resolve(in: snapshot) else { throw T3Error.threadUnavailable }
        workspace = CachedWorkspace(snapshot: snapshot, projectId: latest.projectId,
                                    threadId: latest.threadId, previous: latest)
        open(target)
    }

    func open(_ listing: ThreadListing) {
        guard var selected = workspace, !changingConnection,
              let current = selected.snapshot.thread(listing.id),
              current.projectId == listing.projectId else { return }
        if window?.threadId == listing.id, !needsNewBoundary { return }
        if window?.threadId != listing.id { rememberWindow() }
        selected.projectId = listing.projectId
        selected.threadId = listing.id
        #if DEBUG && targetEnvironment(simulator)
        if session == nil, let update = samples[listing.id] {
            workspace = selected
            window = active.flatMap { recentWindows[DeliveryScope(profile: $0, threadId: listing.id)] }
            receive(update)
            return
        }
        #endif
        if let active, let source = live, !networkWasDown, !suspended, !offline,
           livePhase == .synchronized || liveSelection != nil, window?.threadId != listing.id {
            switchThread(current, selected: selected, profile: active, source: source)
            return
        }
        load(refreshShell: false, selection: selected, resetHistory: window?.threadId == listing.id && needsNewBoundary)
    }

    func openNotification(_ destination: WorkspaceNotifications.Destination) -> Bool {
        guard destination.connection == active?.id, !suspended, !changingConnection, !offline,
              livePhase == .synchronized, let listing = workspace?.snapshot.threads.first(where: { $0.id == destination.thread }),
              !listing.isSubagent else { return false }
        open(listing)
        pendingDecision = destination.decision
        if livePhase == .synchronized { handlePendingDecision() }
        return true
    }

    private func handlePendingDecision() {
        guard let decision = pendingDecision else { return }
        pendingDecision = nil
        guard !suspended, WorkspaceNotifications.shared.enabled, UIApplication.shared.applicationState == .active,
              UIApplication.shared.isProtectedDataAvailable, let thread, window?.threadId == thread.id else { return }
        interactions.submitNotification(decision.context, choice: decision.choice, thread: thread)
    }

    private func switchThread(_ target: ThreadListing, selected: CachedWorkspace, profile: ConnectionProfile, source: LiveWorkspace) {
        let key = DeliveryScope(profile: profile, threadId: target.id)
        let prepared = prefetch?.scope == key ? prefetch?.task : nil
        if prepared == nil { prefetch?.task.cancel() }
        prefetch = nil
        cancelLoad(keepChannel: true)
        let request = generation
        liveSelection = request
        workspace = selected
        let hit = recentWindows.removeValue(forKey: key)
        memoryCacheOrder.removeAll { $0 == key }
        window = hit?.projectId == target.projectId ? hit : nil
        cachedWindow = window != nil
        loading = true
        issue = nil
        shellChanged = true
        loadTask = Task { [weak self] in
            guard let self else { return }
            if window == nil {
                let restored: ReadingWindow?
                if let prepared { restored = await prepared.value }
                else { restored = await cache.window(for: target, connection: profile.id) }
                guard generation == request, !Task.isCancelled else { return }
                if let restored, restored.projectId == target.projectId {
                    window = restored
                    cachedWindow = true
                }
            }
            guard generation == request, !Task.isCancelled else { return }
            writeCheckpoint()
            do {
                try await source.openThread(target, selectionID: request, restoring: window?.restorationSlice)
            } catch {
                guard generation == request, !Task.isCancelled else { return }
                // 切换途中原 socket 已掉线，沿用冷启动的重新鉴权路径。
                load(refreshShell: true)
            }
        }
    }

    private func cancelLoad(keepChannel: Bool = false) {
        pendingDecision = nil
        writeCheckpoint()
        modelTask?.cancel()
        modelTask = nil
        loadingModels = false
        modelIssue = nil
        if !keepChannel { catalog = nil }
        contextUsage = nil
        composer.disconnect(offline: networkWasDown)
        interactions.disconnect()
        generation = UUID()
        loadTask?.cancel()
        loadTask = nil
        if keepChannel {
            livePhase = .connecting
        } else {
            liveTask?.cancel()
            liveTask = nil
            live = nil
            liveSelection = nil
            livePhase = nil
            prefetch?.task.cancel()
            prefetch = nil
        }
        historyTask?.cancel()
        historyTask = nil
        loadingHistory = false
        historyIssue = nil
        loading = false
    }

    private func load(refreshShell: Bool, selection: CachedWorkspace? = nil, resetHistory: Bool = false) {
        guard let session, let active, !suspended else { return }
        cancelLoad()
        if let selection {
            workspace = selection
            if selection.threadId != window?.threadId || selection.projectId != window?.projectId {
                window = nil
                cachedWindow = false
            }
        }
        let request = generation
        loading = true
        issue = nil
        loadTask = Task { [weak self] in
            guard let self else { return }
            defer { if self.generation == request { self.loading = false } }
            do {
                await self.checkpointWrite?.value
                try self.check(request)
                try await self.read(using: session, id: active.id, request: request,
                                    refreshShell: refreshShell, resetHistory: resetHistory)
            } catch is CancellationError {
                return
            } catch {
                guard self.generation == request else { return }
                await self.failed(error as? T3Error ?? .invalidResponse, for: active.id)
            }
        }
    }

    private func read(using session: EnvironmentSession, id: UUID, request: UUID, refreshShell: Bool,
                      resetHistory: Bool) async throws {
        try await cache.retryDiscard(for: id)
        try check(request)
        if restoreSelection {
            let saved = await cache.workspace(for: id)
            try check(request)
            restoreSelection = false
            workspace = saved
        }
        if window == nil, let selected = thread {
            let previous = await cache.window(for: selected, connection: id)
            try check(request)
            window = previous
            cachedWindow = previous != nil
        }
        if !refreshShell, let workspace {
            await saveSelection(workspace, id: id, request: request)
            try check(request)
        }
        if networkWasDown {
            composer.disconnect(offline: true)
            access = nil
            offline = true
            cachedWindow = window != nil
            return
        }
        if refreshShell || access == nil {
            let result = try await session.shell()
            try check(request)
            access = networkWasDown ? nil : result.access
            offline = networkWasDown
            let fresh = CachedWorkspace(snapshot: result.snapshot, projectId: workspace?.projectId,
                                        threadId: workspace?.threadId, previous: workspace)
            if let previous = workspace?.snapshot {
                WorkspaceNotifications.shared.update(from: previous, to: result.snapshot, session: session,
                                                     inBackground: false, timeline: nil, canOperate: false)
            }
            if fresh.threadId != window?.threadId || fresh.projectId != window?.projectId {
                window = nil
                cachedWindow = false
            }
            workspace = fresh
            await saveSelection(fresh, id: id, request: request)
            try check(request)
        }
        guard let workspace else { return }
        var timeline: ThreadTimeline?
        if let selected = thread {
            let result = try await session.thread(selected)
            try check(request)
            let saved = resetHistory ? nil : window?.restorationSlice
            let projection = ThreadTimeline(snapshot: result.snapshot, restoring: saved)
            timeline = projection
            access = networkWasDown ? nil : result.access
            offline = networkWasDown
            if window?.needsAnchor(in: projection) == true {
                // 订阅同步后再沿新游标定位。中途断网时仍有原来的完整窗口和阅读位置。
                cachedWindow = true
            } else {
                let fresh = ReadingWindow(timeline: projection, position: window?.position ?? .bottom)
                window = fresh
                cachedWindow = networkWasDown
                do { try await cache.save(fresh, for: id) }
                catch { if generation == request { saveFailed = true } }
                try check(request)
            }
        }
        guard !networkWasDown else { return }
        let source = LiveWorkspace(session: session, shell: workspace.snapshot, timeline: timeline)
        live = source
        livePhase = .connecting
        liveTask = Task { [weak self] in
            do {
                try await source.run { [weak self] update in
                    guard let self, self.live === source, self.active?.id == id,
                          self.liveSelection == update.selectionID else { return }
                    self.receive(update)
                }
            } catch is CancellationError {
                return
            } catch {
                guard let self, self.live === source, self.active?.id == id else { return }
                await self.failed(error as? T3Error ?? .liveProtocol, for: id)
            }
        }
    }

    private func receive(_ update: LiveUpdate) {
        guard let previous = workspace else { return }
        if update.phase == .reconnecting {
            pendingDecision = nil
            if suspended {
                finishBackground()
                return
            }
        }
        if let target = update.openingThreadId {
            guard target == previous.threadId else { return }
            if previous.snapshot.snapshotSequence != update.shell.snapshotSequence {
                workspace = CachedWorkspace(snapshot: update.shell, projectId: previous.projectId,
                                            threadId: target, previous: previous)
                shellChanged = true
            }
            if update.phase == .reconnecting {
                offline = true
                access = nil
                livePhase = .reconnecting
            }
            return
        }
        if let timeline = update.timeline {
            guard timeline.threadId == previous.threadId,
                  update.shell.thread(timeline.threadId)?.projectId == timeline.projectId else { return }
        }
        let disconnected = networkWasDown || update.phase == .reconnecting
        if let timeline = update.timeline, window?.needsAnchor(in: timeline) == true, let live {
            if livePhase == .synchronized {
                composer.disconnect(offline: disconnected)
                interactions.disconnect()
            }
            livePhase = disconnected ? .reconnecting : .connecting
            offline = disconnected
            access = disconnected ? nil : update.access
            cachedWindow = true
            loading = !disconnected
            guard !disconnected, update.phase == .synchronized, !update.loadingHistory else { return }
            guard update.historyIssue == nil, let cursor = timeline.historyCursor else {
                loading = false
                issue = update.historyIssue ?? .historyBoundary
                historyIssue = issue
                return
            }
            // 每次只取一页，下一次发布时用最新窗口重新判断。离开线程后旧页由 LiveWorkspace 丢弃。
            historyTask?.cancel()
            historyTask = Task { await live.loadEarlier(windowID: timeline.windowID, cursor: cursor, automatic: true) }
            return
        }
        if loading { loading = false }
        let nextAccess = disconnected ? nil : update.access
        let usage = disconnected ? nil : update.timeline?.contextUsage(in: update.shell)
        if usage != contextUsage { contextUsage = usage }
        let phaseChanged = livePhase != update.phase
        if livePhase != update.phase { livePhase = update.phase }
        if access != nextAccess { access = nextAccess }
        if offline != disconnected { offline = disconnected }
        let fetchingHistory = !disconnected && update.loadingHistory
        if loadingHistory != fetchingHistory { loadingHistory = fetchingHistory }
        if historyIssue != update.historyIssue { historyIssue = update.historyIssue }

        let changedWindow = window?.windowID != update.timeline?.windowID
        if changedWindow || disconnected {
            historyTask?.cancel()
            historyTask = nil
        }
        if previous.snapshot != update.shell || previous.threadId != update.timeline?.threadId {
            workspace = CachedWorkspace(snapshot: update.shell, projectId: previous.projectId,
                                        threadId: update.timeline?.threadId, previous: previous)
            shellChanged = true
        }
        let changedBoundary = changedWindow || window?.historyCursor != update.timeline?.historyCursor
        if let timeline = update.timeline {
            if changedBoundary || window?.slice.sequence != timeline.sequence ||
                window?.interactionRevision != timeline.interactionRevision {
                let prior = window?.threadId == timeline.threadId ? window : nil
                window = ReadingWindow(timeline: timeline, position: prior?.position ?? .bottom, previous: prior)
                windowChanged = true
            }
            if !disconnected, update.phase == .synchronized, let active, let live, let nextAccess {
                let address = DeliveryScope(profile: active, threadId: timeline.threadId)
                let canOperate = nextAccess.canOperate && thread?.isProviderNativeSubagent == false
                composer.update(timeline, in: address, shell: update.shell, canOperate: canOperate, channel: live)
                interactions.update(timeline, in: address, shell: update.shell, canOperate: canOperate, channel: live)
                handlePendingDecision()
            } else if phaseChanged || changedWindow {
                composer.disconnect(offline: disconnected)
                interactions.disconnect()
            }
        } else if window != nil {
            writeCheckpoint()
            window = nil
        }
        let cached = disconnected && window != nil
        if cachedWindow != cached { cachedWindow = cached }
        if let session, !disconnected, update.phase == .synchronized {
            WorkspaceNotifications.shared.update(from: previous.snapshot, to: update.shell, session: session,
                                                 inBackground: suspended, timeline: update.timeline,
                                                 canOperate: nextAccess?.canOperate == true, live: live)
            if suspended, !hasBackgroundWork {
                finishBackground()
                return
            }
        }
        if changedBoundary || disconnected {
            writeCheckpoint()
        } else if (shellChanged || windowChanged) && checkpointTimer == nil {
            // 流式正文按帧更新，磁盘每个周期只提交最新投影和阅读位置。
            checkpointTimer = Task { [weak self] in
                do { try await Task.sleep(nanoseconds: 750_000_000) } catch { return }
                self?.writeCheckpoint()
            }
        }
    }

    private var needsNewBoundary: Bool {
        historyIssue == .historyBoundary || historyIssue == .threadMismatch
    }

    func loadEarlier(windowID: UUID, cursor: String?, automatic: Bool) {
        guard let live, let window, window.windowID == windowID, window.historyCursor == cursor,
              canLoadHistory, historyTask == nil, !automatic || historyIssue == nil else { return }
        if needsNewBoundary {
            load(refreshShell: false, resetHistory: true)
            return
        }
        guard let cursor else { return }
        historyTask = Task { [weak self] in
            await live.loadEarlier(windowID: windowID, cursor: cursor, automatic: automatic)
            if !Task.isCancelled { self?.historyTask = nil }
        }
    }

    private func check(_ request: UUID) throws {
        try Task.checkCancellation()
        if generation != request { throw CancellationError() }
    }

    private func saveSelection(_ workspace: CachedWorkspace, id: UUID, request: UUID) async {
        do {
            try await cache.save(workspace, for: id)
            if generation == request { saveFailed = false }
        } catch {
            if generation == request { saveFailed = true }
        }
    }

    private func writeCheckpoint() {
        checkpointTimer?.cancel()
        checkpointTimer = nil
        guard let id = active?.id, shellChanged || windowChanged else { return }
        let selection = shellChanged ? workspace : nil
        let reading = windowChanged ? window : nil
        shellChanged = false
        windowChanged = false
        let request = generation
        let previous = checkpointWrite
        checkpointWrite = Task { [weak self, cache] in
            await previous?.value
            var failed = false
            if let selection {
                do { try await cache.save(selection, for: id) }
                catch { failed = true }
            }
            if let reading {
                do { try await cache.save(reading, for: id) }
                catch { failed = true }
            }
            if self?.generation == request { self?.saveFailed = failed }
        }
    }

    func updatePosition(_ next: ReadingPosition, connection: UUID, windowID: UUID) {
        guard active?.id == connection, let window, window.windowID == windowID,
              !changingConnection, !suspended, next != window.position, next.valid(in: window.rows) == next else { return }
        self.window?.position = next
        guard !windowChanged else { return }
        let previous = checkpointWrite
        checkpointWrite = Task { [cache] in
            await previous?.value
            await cache.record(next, for: window, connection: connection)
        }
    }

    private func failed(_ error: T3Error, for id: UUID) async {
        if suspended { WorkspaceNotifications.shared.endBackground() }
        cancelLoad()
        issue = error
        cachedWindow = window != nil
        switch error {
        case .network, .localNetworkDenied, .transportSecurity, .server:
            composer.disconnect(offline: true)
            access = nil
            offline = true
        case .readDenied, .environmentChanged, .sessionExpired, .sessionRevoked, .sessionChanged,
             .keychain, .proofRejected, .redirect, .unsupportedVersion:
            WorkspaceNotifications.shared.reset()
            clearMemoryCache()
            access = nil
            workspace = nil
            window = nil
            cachedWindow = false
            if [.sessionRevoked, .sessionChanged, .readDenied, .environmentChanged].contains(error) {
                UserDefaults.standard.removeObject(forKey: "files.allowed." + id.uuidString)
                let previous = checkpointWrite
                checkpointWrite = Task { [weak self, cache] in
                    do { try await cache.discard(for: id, after: previous) }
                    catch { if self?.active?.id == id { self?.saveFailed = true } }
                }
                await checkpointWrite?.value
            }
        case .threadMismatch, .threadUnavailable:
            window = nil
            cachedWindow = false
        default: break
        }
    }
}

extension WorkspaceStore {
    func loadModels(refresh: Bool = false) {
        guard let live, livePhase == .synchronized, !loadingModels, refresh || catalog == nil else { return }
        let request = generation
        loadingModels = true
        modelIssue = nil
        modelTask = Task { [weak self] in
            defer { if self?.generation == request { self?.loadingModels = false } }
            do {
                let models = try await live.models()
                guard self?.generation == request else { return }
                self?.catalog = models
            } catch {
                guard self?.generation == request else { return }
                self?.modelIssue = error as? T3Error ?? .network
            }
        }
    }

    func change(_ setting: ThreadSetting, in scope: DeliveryScope) async throws {
        guard let live, canCreateThread, let window, scope == composer.scope else { throw T3Error.operateDenied }
        let request = generation
        try await live.change(setting, scope: scope, windowID: window.windowID)
        try check(request)
    }

    func launch(_ command: ThreadLaunch, in scope: DeliveryScope) async throws {
        guard canCreateThread, let live, scope.connectionId == active?.id else { throw T3Error.operateDenied }
        let request = generation
        let result = try await live.launch(command, scope: scope)
        try check(request)
        let fresh: ShellSnapshot
        if let current = workspace?.snapshot, current.snapshotSequence > result.snapshotSequence { fresh = current }
        else { fresh = result }
        guard let listing = fresh.thread(command.threadId), !listing.isSubagent, listing.projectId == command.projectId else {
            throw T3Error.threadUnavailable
        }
        let next = CachedWorkspace(snapshot: fresh, projectId: command.projectId, threadId: command.threadId,
                                   previous: workspace)
        load(refreshShell: false, selection: next)
    }

    func upload(_ file: URL, info: AttachmentUpload, in scope: DeliveryScope, question: Bool) async throws -> MessageDispatch.Attachment {
        guard let live, canCreateThread, active?.id == scope.connectionId,
              active?.environmentId == scope.environmentId else { throw T3Error.operateDenied }
        #if DEBUG && targetEnvironment(simulator)
        if session == nil, samples[scope.threadId] != nil, SimulatorCapture.requested == .attention {
            guard UIImage(contentsOfFile: file.path) != nil, info.type == .image else { throw T3Error.attachmentUnsupported }
            sampleUploads += 1
            return SimulatorCapture.photoReceipt(info, number: sampleUploads)
        }
        #endif
        let request = generation
        let result = try await live.upload(file, info: info, forQuestion: question)
        try check(request)
        return result
    }

    func download(id: String, name: String, mimeType: String?, in scope: DeliveryScope) async throws -> URL {
        guard let live, livePhase == .synchronized, scope.connectionId == active?.id,
              scope.environmentId == active?.environmentId else { throw T3Error.network }
        let request = generation
        let local = try await live.download(id: id, name: name, mimeType: mimeType)
        do {
            try check(request)
            return local
        } catch {
            try? FileManager.default.removeItem(at: local)
            throw error
        }
    }

    func download(_ source: ChatFileSource, in scope: DeliveryScope) async throws -> URL {
        guard let live, livePhase == .synchronized, scope == composer.scope else { throw T3Error.network }
        #if DEBUG && targetEnvironment(simulator)
        if session == nil, samples[scope.threadId] != nil, SimulatorCapture.requested == .media {
            return try SimulatorCapture.document(source)
        }
        #endif
        let request = generation
        let file = try await live.download(source, scope: scope)
        do {
            try check(request)
            return file
        } catch {
            try? FileManager.default.removeItem(at: file)
            throw error
        }
    }

    func imageData(_ raw: String, name: String? = nil, mimeType: String? = nil,
                   in scope: DeliveryScope) async throws -> Data {
        try await imageData(source: ChatImageSource(raw), name: name, mimeType: mimeType, in: scope)
    }

    func imageData(source: ChatImageSource, name: String? = nil, mimeType: String? = nil,
                   in scope: DeliveryScope) async throws -> Data {
        guard let live, livePhase == .synchronized, let profile = active,
              scope == DeliveryScope(profile: profile, threadId: scope.threadId) else { throw T3Error.network }
        let request = generation
        let bytes: Data
        #if DEBUG && targetEnvironment(simulator)
        if session == nil, samples[scope.threadId] != nil,
           SimulatorCapture.requested == .conversation || SimulatorCapture.requested == .media ||
           SimulatorCapture.requested == .attention || SimulatorCapture.requested == .review || SimulatorCapture.requested == .tools {
            bytes = try SimulatorCapture.image(source)
        } else {
            bytes = try await live.imageData(source, name: name, mimeType: mimeType, scope: scope)
        }
        #else
        bytes = try await live.imageData(source, name: name, mimeType: mimeType, scope: scope)
        #endif
        try check(request)
        guard let source = CGImageSourceCreateWithData(bytes as CFData, nil), CGImageSourceGetCount(source) > 0 else {
            throw T3Error.attachmentUnsupported
        }
        return bytes
    }
}
