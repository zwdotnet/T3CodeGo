import AgentAppCore
import Foundation
import T3ClientCore

struct CachedWorkspace: Codable, Equatable {
    let version: Int
    let snapshot: ShellSnapshot
    let fetchedAt: Date
    var projectId: ProjectID?
    var threadId: ThreadID?
    // 随连接的 shell 一起持久化，兼容早期没有已读标记的缓存。
    private var readActivities: [String: ThreadListing.Attention]?

    init(snapshot: ShellSnapshot, projectId: ProjectID?, threadId: ThreadID?, previous: CachedWorkspace? = nil) {
        version = 1
        self.snapshot = snapshot
        readActivities = previous?.readActivities
        fetchedAt = Date()
        let thread = threadId.flatMap(snapshot.thread)
        self.threadId = thread?.id
        self.projectId = thread?.projectId ?? snapshot.projects.first { $0.id == projectId }?.id ?? snapshot.projects.first?.id
    }

    func attention(for thread: ThreadListing) -> ThreadListing.Attention? {
        thread.attention(after: readActivities?[thread.id.rawValue])
    }

    mutating func markRead(_ thread: ThreadListing) {
        guard let activity = attention(for: thread), case .completed = activity else { return }
        if readActivities == nil { readActivities = [:] }
        readActivities?[thread.id.rawValue] = activity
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
    let windowID: UUID
    let threadId: ThreadID
    let projectId: ProjectID
    let rows: [ReadingItem]
    let finalReplyIDs: Set<String>
    let fetchedAt: Date
    let historyCursor: String?
    let hasMore: Bool
    let slice: TimelineSlice
    let runStatus: String?
    let runUserMessageId: MessageID?
    let activeRunId: RunID?
    let runStartedAt: Date?
    let pendingRequests: Int
    let interactionRevision: UInt64
    var position: ReadingPosition

    func needsAnchor(in next: ThreadTimeline) -> Bool {
        guard threadId == next.threadId, projectId == next.projectId, windowID != next.windowID,
              !position.pinned, let anchor = position.anchor, next.hasMore else { return false }
        return !next.rows.contains { $0.id == anchor }
    }

    /// 同一进程回到前台时，仍可核对磁盘切片以外已加载的正文和锚点。
    /// 冷启动只有落盘范围，继续使用与该范围同事务保存的游标。
    var restorationSlice: TimelineSlice {
        guard rows.count > slice.rows.count else { return slice }
        return TimelineSlice(rows: rows, cursor: historyCursor, hasMore: hasMore,
                             verified: slice.verified, sequence: slice.sequence, pageCursors: slice.pageCursors)
    }

    init(snapshot: ThreadBoundedSnapshot, position: ReadingPosition) {
        self.init(timeline: ThreadTimeline(snapshot: snapshot), position: position)
    }

    init(timeline: ThreadTimeline, position: ReadingPosition, previous: ReadingWindow? = nil) {
        windowID = timeline.windowID
        threadId = timeline.threadId
        projectId = timeline.projectId
        rows = timeline.rows
        finalReplyIDs = timeline.finalReplyIDs
        let receivedAt = Date()
        fetchedAt = receivedAt
        historyCursor = timeline.historyCursor
        hasMore = timeline.hasMore
        slice = timeline.slice(limit: LocalCacheDatabase.maxCachedMessagesPerSession)
        runStatus = timeline.runStatus
        runUserMessageId = timeline.runUserMessageId
        let active = timeline.activeRunId
        activeRunId = active
        let sameRun = previous?.threadId == timeline.threadId && previous?.activeRunId == active
        let serverStart = timeline.runStartedAt.flatMap(SharedDateFormatters.parseISO8601)
        let priorStart = sameRun ? previous?.runStartedAt : nil
        runStartedAt = active == nil ? nil : serverStart ?? priorStart ?? receivedAt
        pendingRequests = timeline.pendingRequestCount
        interactionRevision = timeline.interactionRevision
        self.position = position.valid(in: rows)
    }

    fileprivate init(thread: ThreadListing, state: SessionUIStateRecord, slice: TimelineSlice) {
        windowID = UUID()
        threadId = thread.id
        projectId = thread.projectId
        self.slice = slice
        rows = slice.rows
        let running = thread.isExecuting || thread.waitingForInput
        let unfinished = thread.activeRunId ?? (running ? thread.latestRunId : nil)
        finalReplyIDs = ReadingItem.finalReplyIDs(in: rows, unfinishedRuns: unfinished.map { Set([$0.rawValue]) } ?? [],
                                                  running: running)
        fetchedAt = Date(timeIntervalSince1970: state.lastSyncedAt)
        historyCursor = state.oldestCursor
        hasMore = state.hasMoreRemote
        runStatus = nil
        runUserMessageId = nil
        activeRunId = nil
        runStartedAt = nil
        pendingRequests = 0
        interactionRevision = 0
        position = ReadingPosition(pinned: state.isPinnedToBottom, anchor: state.anchorMessageId).valid(in: rows)
    }
}

/// 使用连接 UUID 分区。只缓存显示窗口，重新上线时总是取权威快照。
actor ReadingCache {
    private struct Row: Codable, Equatable {
        let version: Int
        let projectId: ProjectID
        let item: ReadingItem
        let sequence: UInt64?
        let pageCursor: String?
    }

    private let database: LocalCacheDatabase
    private let directory: URL

    init(database: LocalCacheDatabase, directory: URL? = nil) {
        self.database = database
        self.directory = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(AgentAppIdentity.current.storageDirectoryName, isDirectory: true)
    }

    func flush() {
        database.flushSync()
    }

    private func marker(_ id: UUID) -> URL {
        directory.appendingPathComponent("purge-" + id.uuidString)
    }

    private func blocked(_ id: UUID) -> Bool {
        UserDefaults.standard.bool(forKey: "cache.revoked." + id.uuidString) ||
            FileManager.default.fileExists(atPath: marker(id).path)
    }

    /// 先隔离，再等待已排队的快照。即使 SQLite 删除事务回滚或中途退出也不能重新读出原窗口。
    func discard(for id: UUID, after pending: Task<Void, Never>? = nil) async throws {
        UserDefaults.standard.set(true, forKey: "cache.revoked." + id.uuidString)
        try? Data([1]).write(to: marker(id), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        await pending?.value
        try retryDiscard(for: id)
    }

    func retryDiscard(for id: UUID) throws {
        guard blocked(id) else { return }
        let imagesRemoved = DiskImageCache.shared.invalidateSync(namespace: id)
        let rowsRemoved = database.deleteServerSync(serverId: id.uuidString)
        guard imagesRemoved, rowsRemoved else { throw T3Error.storage }
        if FileManager.default.fileExists(atPath: marker(id).path) {
            try FileManager.default.removeItem(at: marker(id))
        }
        UserDefaults.standard.removeObject(forKey: "cache.revoked." + id.uuidString)
    }

    func workspace(for id: UUID) -> CachedWorkspace? {
        guard !blocked(id) else { return nil }
        return database.loadSessionsSync(CachedWorkspace.self, serverId: id.uuidString, archived: false)
            .first { $0.version == 1 }
    }

    func save(_ workspace: CachedWorkspace, for id: UUID) throws {
        try Task.checkCancellation()
        guard !blocked(id) else { throw T3Error.storage }
        database.upsertSession(id: "shell-v1", sortTimestamp: workspace.fetchedAt.timeIntervalSince1970,
                               value: workspace, serverId: id.uuidString, archived: false)
        guard self.workspace(for: id) == workspace else { throw T3Error.storage }
    }

    func window(for thread: ThreadListing, connection: UUID) -> ReadingWindow? {
        guard !blocked(connection) else { return nil }
        let server = connection.uuidString
        guard let state = database.loadSessionUIStateSync(serverId: server, sessionId: thread.id.rawValue) else { return nil }
        let saved = database.loadMessagesSync(Row.self, serverId: server, sessionId: thread.id.rawValue)
        guard saved.count == state.loadedRemoteRowCount,
              saved.first?.item.id == state.boundaryFirstMessageId,
              saved.allSatisfy({ $0.version == 1 && $0.projectId == thread.projectId && $0.sequence == saved.first?.sequence }),
              Set(saved.map(\.item.id)).count == saved.count else { return nil }
        var cursors: [String: String] = [:]
        for row in saved { cursors[row.item.id] = row.pageCursor }
        let slice = TimelineSlice(rows: saved.map(\.item), cursor: state.oldestCursor, hasMore: state.hasMoreRemote,
                                  verified: state.isBoundaryVerified, sequence: saved.first?.sequence, pageCursors: cursors)
        return ReadingWindow(thread: thread, state: state, slice: slice)
    }

    func save(_ window: ReadingWindow, for id: UUID) throws {
        try Task.checkCancellation()
        guard !blocked(id) else { throw T3Error.storage }
        let slice = window.slice
        let rows = slice.rows
        guard rows.count <= LocalCacheDatabase.maxCachedMessagesPerSession,
              !rows.isEmpty || !slice.hasMore,
              !slice.verified || !slice.hasMore || slice.cursor?.isEmpty == false else { throw T3Error.storage }
        let position = window.position.valid(in: rows)
        let state = SessionUIStateRecord(
            serverId: id.uuidString, sessionId: window.threadId.rawValue,
            lastOpenedAt: Date().timeIntervalSince1970, isPinnedToBottom: position.pinned,
            anchorMessageId: position.anchor, oldestCursor: slice.verified ? slice.cursor : nil,
            hasMoreRemote: slice.hasMore, loadedRemoteRowCount: rows.count,
            lastSyncedAt: window.fetchedAt.timeIntervalSince1970, boundaryFirstMessageId: rows.first?.id,
            isBoundaryVerified: slice.verified
        )
        let values = rows.map { row in
            (id: row.id, value: Row(version: 1, projectId: window.projectId, item: row,
                                    sequence: slice.sequence, pageCursor: slice.pageCursors[row.id]))
        }
        database.saveMessagesAndUIState(values, serverId: state.serverId, sessionId: state.sessionId, uiState: state)
        guard database.loadSessionUIStateSync(serverId: state.serverId, sessionId: state.sessionId) == state,
              database.loadMessagesSync(Row.self, serverId: state.serverId, sessionId: state.sessionId) == values.map(\.value) else {
            throw T3Error.storage
        }
    }

    func record(_ position: ReadingPosition, for window: ReadingWindow, connection: UUID) {
        guard !Task.isCancelled, !blocked(connection),
              var state = database.loadSessionUIStateSync(serverId: connection.uuidString, sessionId: window.threadId.rawValue),
              state.lastSyncedAt == window.fetchedAt.timeIntervalSince1970 else { return }
        let retained = window.slice.rows
        guard position.pinned || retained.contains(where: { $0.id == position.anchor }) else { return }
        state.isPinnedToBottom = position.pinned
        state.anchorMessageId = position.pinned ? nil : position.anchor
        state.lastOpenedAt = Date().timeIntervalSince1970
        database.saveSessionUIState(state)
    }
}
