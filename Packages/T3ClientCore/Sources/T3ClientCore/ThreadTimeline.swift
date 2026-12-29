import Foundation

/// 串行应用到一个线程的可见投影。窗口代次随整窗替换而改变，实时追加保留代次。
public struct ThreadTimeline: Sendable {
    public let windowID = UUID()
    public let threadId: ThreadID
    public let projectId: ProjectID
    public private(set) var rows: [ReadingItem]
    public private(set) var sequence: UInt64
    public private(set) var synchronized = false
    public private(set) var historyBlocked = false
    private var boundaries: HistoryBoundaries
    private var latestOrdinal: UInt64?
    private var runs: [String: ThreadRun]
    private var requests: [String: RuntimeRequest]
    private var subagents: [String: SubagentSummary]
    private var deferredItems: [String: ReadingItem] = [:]
    private var messages: [MessageID: ThreadMessage] = [:]

    public var hasMore: Bool { boundaries.hasMore }
    public var historyCursor: String? { boundaries.cursor }
    public var pendingRequestCount: Int { requests.values.filter { $0.status == "pending" }.count }
    public var runStatus: String? {
        let active = runs.values.filter(\.active)
        let running = active.filter { $0.status != "queued" }
        return running.max { $0.ordinal < $1.ordinal }?.status
            ?? active.first?.status ?? runs.values.max { $0.ordinal < $1.ordinal }?.status
    }

    public init(snapshot: ThreadBoundedSnapshot, restoring saved: TimelineSlice? = nil) {
        let projection = snapshot.projection
        threadId = projection.thread.id
        projectId = projection.thread.projectId
        sequence = snapshot.snapshotSequence
        latestOrdinal = snapshot.latestLocalTurnOrdinal
        runs = Dictionary(projection.runs.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        requests = Dictionary(projection.runtimeRequests.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        subagents = Dictionary(projection.subagents.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        rows = projection.readingItems
        boundaries = HistoryBoundaries(rows: rows, cursor: snapshot.historyCursor, hasMore: snapshot.hasMoreHistory)
        rows = rows.filter(isVisible).map(decorated)
        // 缓存前缀只能与同序号、尾部完全重合的新投影接合。旧格式、断层或已变化的线程从新窗口开始。
        if let saved, saved.verified, saved.sequence == sequence, snapshot.hasMoreHistory,
           !rows.isEmpty, saved.rows.count > rows.count, !saved.hasMore || saved.cursor?.isEmpty == false,
           saved.rows.suffix(rows.count).elementsEqual(rows), Set(saved.rows.map(\.id)).count == saved.rows.count {
            rows = saved.rows
            var cursors = saved.pageCursors
            if let first = projection.readingItems.first { cursors[first.id] = snapshot.historyCursor }
            boundaries = HistoryBoundaries(rows: rows, cursor: saved.cursor, hasMore: saved.hasMore, restored: cursors)
        }
    }

    public func slice(limit: Int) -> TimelineSlice {
        boundaries.slice(rows, sequence: sequence, limit: limit)
    }

    var nextPage: HistoryRequest? {
        guard let cursor = historyCursor, !historyBlocked else { return nil }
        return HistoryRequest(window: windowID, threadId: threadId, cursor: cursor)
    }

    mutating func beginReplay() { synchronized = false }

    mutating func apply(_ change: ThreadChange) throws {
        switch change {
        case .synchronized: synchronized = true
        case .snapshot(let replacement):
            guard replacement.projection.thread.id == threadId,
                  replacement.projection.thread.projectId == projectId else { throw T3Error.threadMismatch }
            if replacement.snapshotSequence >= sequence { self = Self(snapshot: replacement) }
        case .event(let incoming, let source, let mutation):
            guard source == nil || source == threadId else { throw T3Error.threadMismatch }
            guard incoming > sequence else { return }
            try merge(mutation)
            sequence = incoming
        }
    }

    private mutating func merge(_ mutation: ThreadChange.Mutation) throws {
        switch mutation {
        case .skipped: break
        case .message(let value):
            guard value.threadId == threadId else { throw T3Error.threadMismatch }
            messages[value.id] = value
            if let index = rows.firstIndex(where: { $0.local == true && $0.messageId == value.id }) {
                rows[index].text = value.text
                rows[index].streaming = value.streaming
            } else if isVisible(ReadingItem(value)) {
                // 先到的消息可以立即显示，镜像条目到达后会原位接管。
                if hasMore, let id = value.runId, runs[id]?.active != true,
                   !rows.contains(where: { $0.local == true && $0.runId == id }) { return }
                rows.append(ReadingItem(value))
            }
        case .item(let item):
            guard item.threadId == threadId else { throw T3Error.threadMismatch }
            let projected = ProjectedTurnItem(position: 0, visibility: .local, sourceThreadId: threadId,
                                               sourceItemId: item.id, item: item)
            let row = decorated(ReadingItem(projected))
            if let id = row.messageId { messages[id] = nil }
            upsert(row)
        case .run(let run):
            guard run.threadId == threadId else { throw T3Error.threadMismatch }
            runs[run.id] = run
            if run.status == "rolled_back" || run.status == "cancelled" { rows = rows.filter(isVisible) }
        case .request(let request):
            requests[request.id] = request
            for index in rows.indices where rows[index].local == true && rows[index].requestId == request.id {
                rows[index].status = request.status
            }
        case .subagent(let agent):
            guard agent.threadId == threadId else { throw T3Error.threadMismatch }
            subagents[agent.id] = agent
            for index in rows.indices where rows[index].local == true && rows[index].subagentId == agent.id {
                rows[index] = decorated(rows[index])
            }
        }
    }

    private func isVisible(_ row: ReadingItem) -> Bool {
        guard row.local == true, let id = row.runId, let run = runs[id] else { return true }
        if run.status == "rolled_back" { return false }
        return run.status != "cancelled" || row.queuedInput != true
    }

    private func decorated(_ row: ReadingItem) -> ReadingItem {
        guard row.local == true else { return row }
        var result = row
        if let id = row.requestId, let request = requests[id] { result.status = request.status }
        if let id = row.subagentId, let agent = subagents[id] {
            result.status = agent.status
            if result.text.isEmpty { result.text = agent.title ?? "" }
        }
        return result
    }

    private mutating func upsert(_ row: ReadingItem) {
        let index = rows.firstIndex { current in
            current.id == row.id || (row.messageId != nil && current.local == true && current.messageId == row.messageId)
        }
        if let index {
            if !isVisible(row) { rows.remove(at: index); return }
            if rows[index].ordinal == row.ordinal {
                rows[index] = row
                return
            }
            rows.remove(at: index)
        } else if hasMore, let ordinal = row.ordinal, let watermark = latestOrdinal, ordinal <= watermark {
            let knownRun = row.runId.map { id in
                runs[id]?.active == true || rows.contains { $0.local == true && $0.runId == id }
            } ?? false
            if !knownRun {
                deferredItems[row.id] = row
                return
            }
        }
        guard isVisible(row) else { return }
        guard let ordinal = row.ordinal else { rows.append(row); return }
        latestOrdinal = max(latestOrdinal ?? 0, ordinal)
        let insertAt = rows.firstIndex { current in
            guard current.local == true, let other = current.ordinal else { return false }
            return other > ordinal || (other == ordinal && current.id > row.id)
        } ?? rows.endIndex
        rows.insert(row, at: insertAt)
    }

    /// 校验整页后再改变游标。历史响应的 snapshotSequence 不参与实时重放。
    @discardableResult
    mutating func prepend(_ page: ThreadHistoryPage, for request: HistoryRequest) throws -> Bool {
        guard nextPage == request else { return false }
        do {
            try mergeHistory(page)
            return true
        } catch {
            historyBlocked = true
            throw error
        }
    }

    private mutating func mergeHistory(_ page: ThreadHistoryPage) throws {
        var known = Set(rows.map(\.id))
        var visibleMessages = Set(rows.filter { $0.local == true }.compactMap(\.messageId))
        var replacedPlaceholders = Set<String>()
        var older: [ReadingItem] = []
        for value in page.items {
            guard value.sourceItemId == value.item.id,
                  value.visibility != .local || (value.sourceThreadId == threadId && value.item.threadId == threadId)
            else { throw T3Error.threadMismatch }
            var row = ReadingItem(value)
            guard known.insert(row.id).inserted else { continue }
            if row.local == true {
                row = deferredItems[row.id] ?? row
                if let id = row.messageId {
                    if !visibleMessages.insert(id).inserted {
                        // 先到的 message 没有时间线位置。历史镜像接管临时行，已定位的实时条目仍优先。
                        let placeholder = ReadingItem.messageRowID(id)
                        guard known.contains(placeholder), replacedPlaceholders.insert(placeholder).inserted else { continue }
                    }
                    if let newer = messages[id] { row.text = newer.text; row.streaming = newer.streaming }
                }
            }
            if isVisible(row) { older.append(row) }
        }
        try boundaries.advance(page, first: older.first?.id)
        if !replacedPlaceholders.isEmpty { rows.removeAll { replacedPlaceholders.contains($0.id) } }
        for agent in page.subagents ?? [] where agent.threadId == threadId && subagents[agent.id] == nil {
            subagents[agent.id] = agent
        }
        // 页内的正文只补充相应条目，不能把离窗消息作为新的尾部条目追加。
        let details = Dictionary((page.messages ?? []).filter { $0.threadId == threadId }.map { ($0.id, $0) },
                                 uniquingKeysWith: { first, _ in first })
        for index in older.indices {
            let row = older[index]
            if row.local == true, let id = row.messageId, row.text.isEmpty,
               messages[id] == nil, deferredItems[row.id] == nil, let detail = details[id] {
                older[index].text = detail.text
                older[index].streaming = detail.streaming
            }
            deferredItems[row.id] = nil
        }
        rows.insert(contentsOf: older.map(decorated), at: 0)
    }
}
