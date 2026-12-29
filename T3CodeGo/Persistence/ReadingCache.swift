import AgentAppCore
import Foundation
import T3ClientCore

struct CachedWorkspace: Codable, Equatable {
    let version: Int
    let snapshot: ShellSnapshot
    let fetchedAt: Date
    var projectId: ProjectID?
    var threadId: ThreadID?

    init(snapshot: ShellSnapshot, projectId: ProjectID?, threadId: ThreadID?) {
        version = 1
        self.snapshot = snapshot
        fetchedAt = Date()
        let thread = threadId.flatMap(snapshot.thread)
        self.threadId = thread?.id
        self.projectId = thread?.projectId ?? snapshot.projects.first { $0.id == projectId }?.id ?? snapshot.projects.first?.id
    }
}

struct ReadingPosition: Equatable {
    let pinned: Bool
    let anchor: String?
    static let bottom = ReadingPosition(pinned: true, anchor: nil)

    func valid(in rows: [ReadingItem]) -> Self {
        guard !pinned, let anchor, rows.contains(where: { $0.id == anchor }) else { return .bottom }
        return self
    }
}

struct ReadingWindow {
    let threadId: ThreadID
    let projectId: ProjectID
    let rows: [ReadingItem]
    let fetchedAt: Date
    let historyCursor: String?
    let hasMore: Bool
    let verifiedBoundary: Bool
    var position: ReadingPosition

    init(snapshot: ThreadBoundedSnapshot, position: ReadingPosition) {
        let projection = snapshot.projection
        threadId = projection.thread.id
        projectId = projection.thread.projectId
        rows = projection.readingItems
        fetchedAt = Date()
        historyCursor = snapshot.historyCursor
        hasMore = snapshot.hasMoreHistory
        verifiedBoundary = true
        self.position = position.valid(in: rows)
    }

    fileprivate init(thread: ThreadListing, state: SessionUIStateRecord, rows: [ReadingItem]) {
        threadId = thread.id
        projectId = thread.projectId
        self.rows = rows
        fetchedAt = Date(timeIntervalSince1970: state.lastSyncedAt)
        historyCursor = state.oldestCursor
        hasMore = state.hasMoreRemote
        verifiedBoundary = state.isBoundaryVerified
        position = ReadingPosition(pinned: state.isPinnedToBottom, anchor: state.anchorMessageId).valid(in: rows)
    }
}

/// 使用连接 UUID 分区。只缓存显示窗口，重新上线时总是取权威快照。
actor ReadingCache {
    private struct Row: Codable {
        let version: Int
        let projectId: ProjectID
        let item: ReadingItem
    }

    private let database: LocalCacheDatabase
    init(database: LocalCacheDatabase) { self.database = database }

    func flush() {
        database.flushSync()
    }

    func discard(for id: UUID) {
        database.deleteServer(serverId: id.uuidString)
        database.flushSync()
    }

    func workspace(for id: UUID) -> CachedWorkspace? {
        database.loadSessionsSync(CachedWorkspace.self, serverId: id.uuidString, archived: false)
            .first { $0.version == 1 }
    }

    func save(_ workspace: CachedWorkspace, for id: UUID) throws {
        try Task.checkCancellation()
        database.upsertSession(id: "shell-v1", sortTimestamp: workspace.fetchedAt.timeIntervalSince1970,
                               value: workspace, serverId: id.uuidString, archived: false)
        guard self.workspace(for: id) == workspace else { throw T3Error.storage }
    }

    func window(for thread: ThreadListing, connection: UUID) -> ReadingWindow? {
        let server = connection.uuidString
        guard let state = database.loadSessionUIStateSync(serverId: server, sessionId: thread.id.rawValue) else { return nil }
        let saved = database.loadMessagesSync(Row.self, serverId: server, sessionId: thread.id.rawValue)
        guard saved.count == state.loadedRemoteRowCount,
              saved.first?.item.id == state.boundaryFirstMessageId,
              saved.allSatisfy({ $0.version == 1 && $0.projectId == thread.projectId }),
              Set(saved.map(\.item.id)).count == saved.count else { return nil }
        return ReadingWindow(thread: thread, state: state, rows: saved.map(\.item))
    }

    func save(_ window: ReadingWindow, for id: UUID) throws {
        try Task.checkCancellation()
        let rows = Array(window.rows.suffix(LocalCacheDatabase.maxCachedMessagesPerSession))
        // 超过单个窗口的容量时，裁切后不能沿用原窗口的历史游标。
        let complete = window.verifiedBoundary && rows.count == window.rows.count
        let position = window.position.valid(in: rows)
        let state = SessionUIStateRecord(
            serverId: id.uuidString, sessionId: window.threadId.rawValue,
            lastOpenedAt: Date().timeIntervalSince1970, isPinnedToBottom: position.pinned,
            anchorMessageId: position.anchor, oldestCursor: complete ? window.historyCursor : nil,
            hasMoreRemote: window.hasMore || !complete, loadedRemoteRowCount: rows.count,
            lastSyncedAt: window.fetchedAt.timeIntervalSince1970, boundaryFirstMessageId: rows.first?.id,
            isBoundaryVerified: complete
        )
        let values = rows.map { (id: $0.id, value: Row(version: 1, projectId: window.projectId, item: $0)) }
        database.saveMessagesAndUIState(values, serverId: state.serverId, sessionId: state.sessionId, uiState: state)
        guard database.loadSessionUIStateSync(serverId: state.serverId, sessionId: state.sessionId) == state else {
            throw T3Error.storage
        }
    }

    func record(_ position: ReadingPosition, for window: ReadingWindow, connection: UUID) {
        guard !Task.isCancelled,
              var state = database.loadSessionUIStateSync(serverId: connection.uuidString, sessionId: window.threadId.rawValue),
              state.lastSyncedAt == window.fetchedAt.timeIntervalSince1970 else { return }
        let retained = window.rows.suffix(state.loadedRemoteRowCount)
        guard position.pinned || retained.contains(where: { $0.id == position.anchor }) else { return }
        state.isPinnedToBottom = position.pinned
        state.anchorMessageId = position.pinned ? nil : position.anchor
        state.lastOpenedAt = Date().timeIntervalSince1970
        database.saveSessionUIState(state)
    }
}
