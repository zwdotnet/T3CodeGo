import AgentAppCore
import Foundation
import Network
import SwiftUI
import T3ClientCore

@MainActor
final class WorkspaceStore: ObservableObject {
    @Published private(set) var directory = ConnectionDirectory()
    @Published private(set) var workspace: CachedWorkspace?
    @Published private(set) var window: ReadingWindow? {
        didSet {
            guard oldValue?.threadId != window?.threadId else { return }
            let address = active.flatMap { host in window.map { DeliveryScope(profile: host, threadId: $0.threadId) } }
            composer.select(address)
            interactions.select(address)
        }
    }
    @Published private(set) var access: SessionAccess?
    @Published private(set) var issue: T3Error?
    @Published private(set) var changingConnection = false
    @Published private(set) var loading = false
    @Published private(set) var cachedWindow = false
    @Published private(set) var offline = false
    @Published private(set) var saveFailed = false
    @Published private(set) var livePhase: LiveUpdate.Phase?
    @Published private(set) var loadingHistory = false
    @Published private(set) var historyIssue: T3Error?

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
    private var liveTask: Task<Void, Never>?
    private var historyTask: Task<Void, Never>?
    private var checkpointTimer: Task<Void, Never>?
    private var checkpointWrite: Task<Void, Never>?
    private var shellChanged = false
    private var windowChanged = false
    private var generation = UUID()
    private var restoreSelection = false
    private var started = false
    private var suspended = false
    private var networkWasDown = false

    var active: ConnectionProfile? { directory.active }
    var canLoadHistory: Bool { livePhase == .synchronized && !offline && !loadingHistory }
    var thread: ThreadListing? {
        guard let workspace, let id = workspace.threadId else { return nil }
        return workspace.snapshot.thread(id)
    }
    var project: ProjectSummary? {
        guard let workspace else { return nil }
        return workspace.snapshot.projects.first { $0.id == workspace.projectId }
    }

    init(database: LocalCacheDatabase, service: T3Service = T3Service(), delivery: DeliveryStore = DeliveryStore(),
         directory: URL? = nil) {
        self.service = service
        composer = ComposerStore(storage: delivery)
        connections = ConnectionStorage(vault: vault, database: database, directory: directory)
        cache = ReadingCache(database: database)
    }

    #if DEBUG && targetEnvironment(simulator)
    func showCapture(_ profile: ConnectionProfile?, update: LiveUpdate?) {
        started = true
        guard let profile, let update, let timeline = update.timeline else { return }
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
    }

    private func networkChanged(down: Bool) {
        let restored = networkWasDown && !down
        networkWasDown = down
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

    func suspend() {
        suspended = true
        cancelLoad()
        access = nil
    }

    func resume() {
        guard suspended else { return }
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
        cancelLoad()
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

    func chooseProject(_ id: ProjectID) {
        guard var selected = workspace, !changingConnection else { return }
        selected.projectId = id
        selected.threadId = nil
        load(refreshShell: false, selection: selected)
    }

    func open(_ listing: ThreadListing) {
        guard var selected = workspace, !changingConnection,
              selected.snapshot.thread(listing.id)?.projectId == listing.projectId else { return }
        selected.projectId = listing.projectId
        selected.threadId = listing.id
        load(refreshShell: false, selection: selected, resetHistory: window?.threadId == listing.id && needsNewBoundary)
    }

    private func cancelLoad() {
        writeCheckpoint()
        composer.disconnect(offline: networkWasDown)
        interactions.disconnect()
        generation = UUID()
        loadTask?.cancel()
        loadTask = nil
        liveTask?.cancel()
        liveTask = nil
        live = nil
        livePhase = nil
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
            let fresh = CachedWorkspace(snapshot: result.snapshot, projectId: workspace?.projectId, threadId: workspace?.threadId)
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
            let fresh = ReadingWindow(timeline: projection, position: window?.position ?? .bottom)
            access = networkWasDown ? nil : result.access
            window = fresh
            cachedWindow = networkWasDown
            offline = networkWasDown
            do { try await cache.save(fresh, for: id) }
            catch { if generation == request { saveFailed = true } }
            try check(request)
        }
        guard !networkWasDown else { return }
        let source = LiveWorkspace(session: session, shell: workspace.snapshot, timeline: timeline)
        live = source
        livePhase = .connecting
        liveTask = Task { [weak self] in
            do {
                try await source.run { [weak self] update in
                    guard let self, self.generation == request, self.active?.id == id else { return }
                    self.receive(update)
                }
            } catch is CancellationError {
                return
            } catch {
                guard let self, self.generation == request else { return }
                await self.failed(error as? T3Error ?? .liveProtocol, for: id)
            }
        }
    }

    private func receive(_ update: LiveUpdate) {
        guard let previous = workspace else { return }
        if let timeline = update.timeline {
            guard timeline.threadId == previous.threadId,
                  update.shell.thread(timeline.threadId)?.projectId == timeline.projectId else { return }
        }
        let disconnected = networkWasDown || update.phase == .reconnecting
        let nextAccess = disconnected ? nil : update.access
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
                                        threadId: update.timeline?.threadId)
            shellChanged = true
        }
        let changedBoundary = changedWindow || window?.historyCursor != update.timeline?.historyCursor
        if let timeline = update.timeline {
            if changedBoundary || window?.slice.sequence != timeline.sequence ||
                window?.interactionRevision != timeline.interactionRevision {
                window = ReadingWindow(timeline: timeline, position: window?.position ?? .bottom)
                windowChanged = true
            }
            if !disconnected, update.phase == .synchronized, let active, let live, let nextAccess {
                let address = DeliveryScope(profile: active, threadId: timeline.threadId)
                composer.update(timeline, in: address, shell: update.shell, canOperate: nextAccess.canOperate, channel: live)
                interactions.update(timeline, in: address, shell: update.shell, canOperate: nextAccess.canOperate, channel: live)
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
            access = nil
            workspace = nil
            window = nil
            cachedWindow = false
            if [.sessionRevoked, .sessionChanged, .readDenied, .environmentChanged].contains(error) {
                let previous = checkpointWrite
                checkpointWrite = Task { [cache] in
                    await previous?.value
                    await cache.discard(for: id)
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
