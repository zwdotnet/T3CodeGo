import Foundation

/// 队列和正在执行的运行可以同时存在。中断始终指向已核实的执行项。
public struct ThreadControls: Equatable, Sendable {
    public let canStart: Bool
    public let activeRunId: RunID?
    public let archived: Bool
    public var canQueue: Bool { !archived && activeRunId != nil }
}

/// 串行应用到一个线程的可见投影。窗口代次随整窗替换而改变，实时追加保留代次。
public struct ThreadTimeline: Sendable {
    public let windowID = UUID()
    public let threadId: ThreadID
    public let projectId: ProjectID
    public private(set) var rows: [ReadingItem]
    public private(set) var sequence: UInt64
    private var usageByProviderThread: [String: ContextUsage] = [:]

    public func contextUsage(in shell: ShellSnapshot) -> ContextUsage? {
        guard let id = shell.thread(threadId)?.activeProviderThreadId else { return nil }
        return usageByProviderThread[id]
    }
    public private(set) var synchronized = false
    public private(set) var historyBlocked = false
    /// 只取本线程的权威用户消息。恢复的缓存前缀与继承行都不能用来确认发件箱。
    public private(set) var confirmedUserMessageIDs = Set<MessageID>()
    private var boundaries: HistoryBoundaries
    private var latestOrdinal: UInt64?
    private var runs: [String: ThreadRun]
    private var requests: [String: RuntimeRequest]
    private var forms: [TurnItemID: RequestForm] = [:]
    private var queuedUsers: [MessageID: ThreadMessage] = [:]
    private var verifiedThrough: [InteractionID: UInt64] = [:]
    public private(set) var interactionRevision: UInt64 = 0
    private var subagents: [String: SubagentSummary]
    private var deferredItems: [String: ReadingItem] = [:]
    private var messages: [MessageID: ThreadMessage] = [:]

    public var hasMore: Bool { boundaries.hasMore }
    public var historyCursor: String? { boundaries.cursor }
    public var pendingRequestCount: Int { requests.values.filter { $0.status == "pending" }.count }
    public var queuedMessages: [QueuedMessage] {
        let queued = runs.values.filter { $0.status == "queued" }
        guard !queued.isEmpty else { return [] }
        let active = activeRunId
        return queued.sorted { left, right in
            let a = left.queuePosition.flatMap(UInt64.init(exactly:)) ?? left.ordinal
            let b = right.queuePosition.flatMap(UInt64.init(exactly:)) ?? right.ordinal
            return (a, left.ordinal, left.id.rawValue) < (b, right.ordinal, right.id.rawValue)
        }.map { run in
            QueuedMessage(run: run, message: run.userMessageId.flatMap { queuedUsers[$0] }, activeRunId: active)
        }
    }

    public var pendingRequests: [PendingRequest] {
        requests.values.filter { $0.status == "pending" }.map { request in
            let matches = forms.values.filter { $0.matches(request) }
            return PendingRequest(threadId: threadId, request: request, form: matches.count == 1 ? matches.first : nil)
        }.sorted { ($0.form?.ordinal ?? .max, $0.id) < ($1.form?.ordinal ?? .max, $1.id) }
    }

    public func requestStatus(_ id: String) -> String? { requests[id]?.status }
    public func runStatus(_ id: RunID) -> String? { runs[id.rawValue]?.status }

    public var missingInteractionDetails: Bool {
        pendingRequests.contains { $0.form == nil && ["live", "message"].contains($0.request.responseCapability?.type ?? "") } ||
            queuedMessages.contains { $0.text == nil }
    }
    private var currentRun: ThreadRun? {
        runs.values.filter(\.interruptible).max { $0.ordinal < $1.ordinal }
            ?? runs.values.filter { $0.status == "queued" }.min { $0.ordinal < $1.ordinal }
            ?? runs.values.max { $0.ordinal < $1.ordinal }
    }
    public var runStatus: String? { currentRun?.status }
    public var runUserMessageId: MessageID? { currentRun?.userMessageId }
    public var activeRunId: RunID? {
        guard let run = currentRun, run.interruptible else { return nil }
        return run.id
    }
    public var runStartedAt: String? { currentRun?.start }

    public var finalReplyIDs: Set<String> {
        let unfinished = runs.values.lazy.filter { $0.status != "completed" }.map { $0.id.rawValue }
        return ReadingItem.finalReplyIDs(in: rows, unfinishedRuns: Set(unfinished), running: activeRunId != nil)
    }

    public func controls(in shell: ShellSnapshot) -> ThreadControls {
        guard let thread = shell.threads.first(where: { $0.id == threadId && $0.projectId == projectId }) else {
            return ThreadControls(canStart: false, activeRunId: nil, archived: true)
        }
        if thread.isProviderNativeSubagent {
            return ThreadControls(canStart: false, activeRunId: nil, archived: false)
        }
        let run = currentRun
        let idle = ["idle", "completed", "failed", "interrupted", "cancelled", "rolled_back"]
        let canStart = idle.contains(thread.status) && idle.contains(run?.status ?? "idle") &&
            thread.activeRunId == nil && thread.activityRunStatus == nil &&
            thread.pendingRuntimeRequest == nil && pendingRequestCount == 0
        let target = run.flatMap { value -> RunID? in
            guard value.interruptible, thread.activeRunId == nil || thread.activeRunId == value.id else { return nil }
            return value.id
        }
        return ThreadControls(canStart: canStart, activeRunId: target, archived: false)
    }

    public init(snapshot: ThreadBoundedSnapshot, restoring saved: TimelineSlice? = nil) {
        let projection = snapshot.projection
        threadId = projection.thread.id
        projectId = projection.thread.projectId
        sequence = snapshot.snapshotSequence
        latestOrdinal = snapshot.latestLocalTurnOrdinal
        runs = Dictionary(projection.runs.map { ($0.id.rawValue, $0) }, uniquingKeysWith: { _, last in last })
        requests = Dictionary(projection.runtimeRequests.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        subagents = Dictionary(projection.subagents.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        for provider in projection.providerThreads where provider.appThreadId == projection.thread.id {
            usageByProviderThread[provider.id] = provider.contextUsage
        }
        let projected = projection.readingItems
        rows = projected
        boundaries = HistoryBoundaries(rows: rows, cursor: snapshot.historyCursor, hasMore: snapshot.hasMoreHistory)
        for form in projection.requestForms where requests[form.requestId]?.finished != true { forms[form.id] = form }
        recordUsers(projection.messages, items: projection.visibleTurnItems)
        rows = rows.filter(isVisible).map(decorated)
        // 缓存前缀只能与同序号、尾部完全重合的新投影接合。旧格式、断层或已变化的线程从新窗口开始。
        if let saved, saved.verified, saved.sequence == sequence, snapshot.hasMoreHistory,
           !rows.isEmpty, saved.rows.count > rows.count, !saved.hasMore || saved.cursor?.isEmpty == false,
           saved.rows.suffix(rows.count).elementsEqual(rows), Set(saved.rows.map(\.id)).count == saved.rows.count {
            rows = saved.rows
            var cursors = saved.pageCursors
            if let first = projected.first { cursors[first.id] = snapshot.historyCursor }
            boundaries = HistoryBoundaries(rows: rows, cursor: saved.cursor, hasMore: saved.hasMore, restored: cursors)
        }
    }

    private mutating func recordUsers(_ entries: [ThreadMessage], items: [ProjectedTurnItem]) {
        for message in entries where message.threadId == threadId && message.role == .user {
            confirmedUserMessageIDs.insert(message.id)
            if let id = message.runId, runs[id]?.status == "queued", queuedUsers[message.id] == nil {
                queuedUsers[message.id] = message
            }
        }
        for entry in items where entry.visibility == .local {
            if entry.item.type == "user_message", let id = entry.item.messageId { confirmedUserMessageIDs.insert(id) }
            if let form = entry.item.requestForm, requests[form.requestId]?.finished != true, forms[form.id] == nil {
                forms[form.id] = form
            }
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
            if replacement.snapshotSequence >= sequence {
                let observed = confirmedUserMessageIDs
                let finished = requests.filter { $0.value.finished }
                let verified = verifiedThrough
                let previous = self
                self = Self(snapshot: replacement)
                confirmedUserMessageIDs.formUnion(observed)
                requests.merge(finished) { _, terminal in terminal }
                // HTTP 定点核对可能已看到订阅下一帧之后的状态。
                for (target, watermark) in verified where watermark > sequence {
                    updateInteraction(target, from: previous, through: watermark)
                }
                rows = rows.map(decorated)
            }
        case .event(let incoming, let source, let mutation):
            guard source == nil || source == threadId else { throw T3Error.threadMismatch }
            guard incoming > sequence else { return }
            let applied = mutation.target.flatMap { verifiedThrough[$0] } ?? 0
            if incoming > applied { try merge(mutation, at: incoming) }
            sequence = incoming
            if !verifiedThrough.isEmpty { verifiedThrough = verifiedThrough.filter { $0.value > incoming } }
        }
    }

    private mutating func merge(_ mutation: ThreadChange.Mutation, at incoming: UInt64) throws {
        switch mutation {
        case .skipped: break
        case .providerThread(let value):
            usageByProviderThread[value.id] = value.appThreadId == threadId ? value.contextUsage : nil
        case .message(let value):
            guard value.threadId == threadId else { throw T3Error.threadMismatch }
            if value.role == .user {
                confirmedUserMessageIDs.insert(value.id)
                if let id = value.runId, runs[id] == nil || runs[id]?.status == "queued" { queuedUsers[value.id] = value }
            }
            messages[value.id] = value
            if let index = rows.firstIndex(where: { $0.local == true && $0.messageId == value.id }) {
                rows[index].merge(value, replaceBody: true)
            } else if let key = deferredItems.first(where: { $0.value.messageId == value.id })?.key {
                deferredItems[key]?.merge(value, replaceBody: true)
            } else if isVisible(ReadingItem(value)) {
                // 先到的消息可以立即显示，镜像条目到达后会原位接管。
                if hasMore, let id = value.runId, runs[id]?.active != true,
                   !rows.contains(where: { $0.local == true && $0.runId == id }) { return }
                rows.append(ReadingItem(value))
            }
        case .item(let item):
            guard item.threadId == threadId else { throw T3Error.threadMismatch }
            if let id = item.requestId, requests[id]?.finished != true, incoming > verifiedThrough[.request(id)] ?? 0 {
                forms[item.id] = item.requestForm
            }
            if item.type == "user_message", let id = item.messageId { confirmedUserMessageIDs.insert(id) }
            let projected = ProjectedTurnItem(position: 0, visibility: .local, sourceThreadId: threadId,
                                               sourceItemId: item.id, item: item)
            let detail = item.messageId.flatMap { messages[$0] }
            var row = decorated(ReadingItem(projected, detail: detail))
            if item.textOmitted, detail == nil, let id = row.messageId,
               let prior = rows.first(where: { $0.local == true && $0.messageId == id && $0.kind == row.kind }) {
                row.text = prior.text
            }
            if let messageId = row.messageId, let queued = queuedUsers[messageId] { row.text = queued.text }
            upsert(row)
            if let id = row.messageId { messages[id] = nil }
        case .run(let run):
            guard run.threadId == threadId else { throw T3Error.threadMismatch }
            updateRun(run)
            if run.status != "queued", let id = run.userMessageId { queuedUsers[id] = nil }
            if run.status == "rolled_back" || run.status == "cancelled" { rows = rows.filter(isVisible) }
        case .request(let request):
            guard requests[request.id]?.finished != true else { return }
            requests[request.id] = request
            if request.finished { forms = forms.filter { $0.value.requestId != request.id } }
            for index in rows.indices where rows[index].local == true && rows[index].requestId == request.id {
                rows[index] = decorated(rows[index])
            }
        case .subagent(let agent):
            guard agent.threadId == threadId else { throw T3Error.threadMismatch }
            subagents[agent.id] = agent
            for index in rows.indices where rows[index].local == true && rows[index].subagentId == agent.id {
                rows[index] = decorated(rows[index])
            }
        }
    }

    private mutating func updateRun(_ run: ThreadRun) {
        let previous = runs.updateValue(run, forKey: run.id.rawValue)
        guard previous?.issue != run.issue || previous?.completedAt != run.completedAt else { return }
        for index in rows.indices where rows[index].local == true && rows[index].runId == run.id.rawValue {
            rows[index] = decorated(rows[index])
        }
    }

    private func isVisible(_ row: ReadingItem) -> Bool {
        guard row.local == true, let id = row.runId, let run = runs[id] else { return true }
        if run.status == "rolled_back" { return false }
        if run.status == "cancelled" {
            return row.queuedInput != true && !(row.queuedInput == nil && row.messageId != nil && row.messageId == run.userMessageId)
        }
        return true
    }

    private func decorated(_ row: ReadingItem) -> ReadingItem {
        guard row.local == true else { return row }
        var result = row
        if let id = row.runId, let run = runs[id] { result.runIssue = run.issue }
        if row.kind == .assistant, !row.streaming, row.completedAt == nil, row.updatedAt == nil,
           let id = row.runId { result.completedAt = runs[id]?.completedAt }
        if let id = row.requestId, let request = requests[id] {
            result.status = request.status
            result.decision = request.decision
        }
        if let id = row.subagentId, let agent = subagents[id] {
            result.status = agent.status
            if result.text.isEmpty { result.text = agent.title ?? "" }
        }
        return result
    }

    private mutating func upsert(_ incoming: ReadingItem) {
        var row = incoming
        let index = rows.firstIndex { current in
            current.id == row.id || (row.messageId != nil && current.local == true && current.messageId == row.messageId)
        }
        if let index {
            if !isVisible(row) { rows.remove(at: index); return }
            if let id = row.messageId, rows[index].messageId == id, rows[index].kind == row.kind {
                row.attachments = row.attachments ?? rows[index].attachments
                row.startedAt = row.startedAt ?? rows[index].startedAt
                row.updatedAt = row.updatedAt ?? rows[index].updatedAt
                row.runId = row.runId ?? rows[index].runId
            }
            if rows[index].ordinal == row.ordinal {
                rows[index] = row
                return
            }
            rows.remove(at: index)
        }
        if hasMore, let ordinal = row.ordinal {
            // 无序号的临时消息也要经过历史边界判断。已经定位到左边界之前的镜像只能由该页接管。
            let first = rows.first { $0.local == true && $0.ordinal != nil }?.ordinal
            let beforeWindow = first.map { ordinal < $0 } ?? false
            let historical = latestOrdinal.map { ordinal <= $0 } ?? false
            let knownRun = row.runId.map { id in
                runs[id]?.active == true || rows.contains { $0.local == true && $0.runId == id }
            } ?? false
            if beforeWindow || (historical && index == nil && !knownRun) {
                if let id = row.messageId, let detail = messages[id] { row.merge(detail, replaceBody: true) }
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
        let details = Dictionary((page.messages ?? []).filter { $0.threadId == threadId }.map { ($0.id, $0) },
                                 uniquingKeysWith: { first, _ in first })
        for value in page.items {
            guard value.sourceItemId == value.item.id,
                  value.visibility != .local || (value.sourceThreadId == threadId && value.item.threadId == threadId)
            else { throw T3Error.threadMismatch }
            var row = ReadingItem(value, detail: value.item.messageId.flatMap { details[$0] })
            guard known.insert(row.id).inserted else { continue }
            if row.local == true {
                row = deferredItems[row.id] ?? row
                if let id = row.messageId {
                    if !visibleMessages.insert(id).inserted {
                        // 先到的 message 没有时间线位置。历史镜像接管临时行，已定位的实时条目仍优先。
                        let placeholder = ReadingItem.messageRowID(id)
                        guard known.contains(placeholder), replacedPlaceholders.insert(placeholder).inserted else { continue }
                    }
                    if let newer = messages[id] { row.merge(newer, replaceBody: true) }
                }
            }
            if isVisible(row) { older.append(row) }
        }
        try boundaries.advance(page, first: older.first?.id)
        recordUsers(page.messages ?? [], items: page.items)
        if !replacedPlaceholders.isEmpty { rows.removeAll { replacedPlaceholders.contains($0.id) } }
        for agent in page.subagents ?? [] where agent.threadId == threadId && subagents[agent.id] == nil {
            subagents[agent.id] = agent
        }
        for row in older { deferredItems[row.id] = nil }
        rows.insert(contentsOf: older.map(decorated), at: 0)
    }
}

extension ThreadTimeline {
    func acceptsVerification(_ watermark: UInt64, for target: InteractionID) -> Bool {
        watermark >= sequence && watermark >= (verifiedThrough[target] ?? 0)
    }

    /// 核对只替换对应的运行或请求，不推进订阅序号，不重置历史位置或其他流式正文。
    mutating func reconcileInteractions(from snapshot: ThreadTimeline, targets: Set<InteractionID>) {
        guard snapshot.threadId == threadId, snapshot.projectId == projectId, snapshot.sequence >= sequence else { return }
        for target in targets { updateInteraction(target, from: snapshot, through: snapshot.sequence) }
    }

    private mutating func updateInteraction(_ target: InteractionID, from fresh: ThreadTimeline, through watermark: UInt64) {
        guard acceptsVerification(watermark, for: target) else { return }
        switch target {
        case .queue(let id):
            guard let run = fresh.runs[id.rawValue] else { return }
            updateRun(run)
            if let messageId = run.userMessageId {
                let message = fresh.queuedUsers[messageId]
                queuedUsers[messageId] = message
                if let message {
                    confirmedUserMessageIDs.insert(messageId)
                    for index in rows.indices where rows[index].local == true && rows[index].messageId == messageId {
                        rows[index].text = message.text
                        rows[index].attachments = message.attachments
                    }
                }
            }
            if run.status == "cancelled" || run.status == "rolled_back" { rows = rows.filter(isVisible) }
        case .request(let id):
            guard let request = fresh.requests[id], requests[id]?.finished != true else { return }
            requests[id] = request
            forms = forms.filter { $0.value.requestId != id }
            for form in fresh.forms.values where form.requestId == id { forms[form.id] = form }
            for index in rows.indices where rows[index].local == true && rows[index].requestId == id {
                rows[index] = decorated(rows[index])
            }
        }
        verifiedThrough[target] = watermark > sequence ? watermark : nil
        interactionRevision &+= 1
    }
}

private extension ThreadChange.Mutation {
    var target: InteractionID? {
        switch self {
        case .request(let request): return .request(request.id)
        case .run(let run): return .queue(run.id)
        case .message(let message) where message.role == .user:
            return message.runId.flatMap(RunID.init).map(InteractionID.queue)
        default: return nil
        }
    }
}
