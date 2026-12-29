import AgentAppCore
import Foundation
import Network
import SwiftUI
import T3ClientCore

@MainActor
final class WorkspaceStore: ObservableObject {
    @Published private(set) var directory = ConnectionDirectory()
    @Published private(set) var workspace: CachedWorkspace?
    @Published private(set) var window: ReadingWindow?
    @Published private(set) var access: SessionAccess?
    @Published private(set) var issue: T3Error?
    @Published private(set) var changingConnection = false
    @Published private(set) var loading = false
    @Published private(set) var cachedWindow = false
    @Published private(set) var offline = false
    @Published private(set) var saveFailed = false

    let service = T3Service()
    private let vault = KeychainCredentialVault()
    private let connections: ConnectionStorage
    private let cache: ReadingCache
    private let monitor = NWPathMonitor()
    private var session: EnvironmentSession?
    private var loadTask: Task<Void, Never>?
    private var generation = UUID()
    private var restoreSelection = false
    private var started = false
    private var networkWasDown = false

    var active: ConnectionProfile? { directory.active }
    var thread: ThreadListing? {
        guard let workspace, let id = workspace.threadId else { return nil }
        return workspace.snapshot.thread(id)
    }
    var project: ProjectSummary? {
        guard let workspace else { return nil }
        return workspace.snapshot.projects.first { $0.id == workspace.projectId }
    }

    init(database: LocalCacheDatabase) {
        connections = ConnectionStorage(vault: vault, database: database)
        cache = ReadingCache(database: database)
    }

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
        guard active != nil, !changingConnection else { return }
        if down {
            offline = true
            access = nil
            cachedWindow = window != nil
        } else if restored { refresh() }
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
        await cache.flush()
        do {
            directory = try await operation()
        } catch {
            changingConnection = false
            if let active { session = EnvironmentSession(profile: active, vault: vault, service: service) }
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
        load(refreshShell: true)
    }

    func chooseProject(_ id: ProjectID) {
        guard var selected = workspace, !changingConnection else { return }
        selected.projectId = id
        selected.threadId = nil
        workspace = selected
        window = nil
        cachedWindow = false
        load(refreshShell: false)
    }

    func open(_ listing: ThreadListing) {
        guard var selected = workspace, !changingConnection,
              selected.snapshot.thread(listing.id)?.projectId == listing.projectId else { return }
        selected.projectId = listing.projectId
        selected.threadId = listing.id
        workspace = selected
        if window?.threadId != listing.id {
            window = nil
            cachedWindow = false
        }
        load(refreshShell: false)
    }

    private func cancelLoad() {
        generation = UUID()
        loadTask?.cancel()
        loadTask = nil
        loading = false
    }

    private func load(refreshShell: Bool) {
        guard let session, let active else { return }
        cancelLoad()
        let request = generation
        loading = true
        if refreshShell || !offline { issue = nil }
        loadTask = Task { [weak self] in
            guard let self else { return }
            defer { if self.generation == request { self.loading = false } }
            do {
                try await self.read(using: session, id: active.id, request: request, refreshShell: refreshShell)
            } catch is CancellationError {
                return
            } catch {
                guard self.generation == request else { return }
                await self.failed(error as? T3Error ?? .invalidResponse, for: active.id)
            }
        }
    }

    private func read(using session: EnvironmentSession, id: UUID, request: UUID, refreshShell: Bool) async throws {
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
            if offline { return }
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
        guard let selected = thread else { return }
        let result = try await session.thread(selected)
        try check(request)
        let fresh = ReadingWindow(snapshot: result.snapshot, position: window?.position ?? .bottom)
        access = networkWasDown ? nil : result.access
        window = fresh
        cachedWindow = networkWasDown
        offline = networkWasDown
        do { try await cache.save(fresh, for: id) }
        catch { if generation == request { saveFailed = true } }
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

    func updatePosition(_ next: ReadingPosition, threadId: ThreadID, fetchedAt: Date) {
        guard let active, let window, window.threadId == threadId, window.fetchedAt == fetchedAt,
              !changingConnection, next != window.position, next.pinned || next.anchor != nil else { return }
        self.window?.position = next
        let request = generation
        Task {
            guard generation == request else { return }
            await cache.record(next, for: window, connection: active.id)
        }
    }

    private func failed(_ error: T3Error, for id: UUID) async {
        issue = error
        cachedWindow = window != nil
        switch error {
        case .network, .localNetworkDenied, .transportSecurity, .server:
            access = nil
            offline = true
        case .readDenied, .environmentChanged, .sessionExpired, .sessionRevoked, .sessionChanged,
             .keychain, .proofRejected, .redirect, .unsupportedVersion:
            access = nil
            workspace = nil
            window = nil
            cachedWindow = false
            if [.sessionRevoked, .sessionChanged, .readDenied, .environmentChanged].contains(error) {
                await cache.discard(for: id)
            }
        case .threadMismatch, .threadUnavailable:
            window = nil
            cachedWindow = false
        default: break
        }
    }
}
