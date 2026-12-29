import Foundation

struct HistoryRequest: Equatable, Sendable {
    let window: UUID
    let threadId: ThreadID
    let cursor: String
}

struct ThreadHistoryPage: Decodable, Sendable {
    let snapshotSequence: UInt64
    let items: [ProjectedTurnItem]
    let nextCursor: String?
    let hasMoreHistory: Bool
    let detached: Bool?
    let messages: [ThreadMessage]?
    let subagents: [SubagentSummary]?
}

/// 只保存已确认的可见行。sequence 只用于核对新 HTTP 快照，不能单独作为订阅起点。
public struct TimelineSlice: Sendable {
    public let rows: [ReadingItem]
    public let cursor: String?
    public let hasMore: Bool
    public let verified: Bool
    public let sequence: UInt64?
    public let pageCursors: [String: String]

    public init(rows: [ReadingItem], cursor: String?, hasMore: Bool, verified: Bool, sequence: UInt64?,
                pageCursors: [String: String] = [:]) {
        self.rows = rows
        self.cursor = cursor
        self.hasMore = hasMore
        self.verified = verified
        self.sequence = sequence
        self.pageCursors = pageCursors
    }
}

/// 以首行 ID 标记每个完整页的左边界。尾部实时插入会改变行数，不改变游标指向。
struct HistoryBoundaries: Sendable {
    private var checkpoints: [String: String] = [:]
    private var consumed = Set<String>()
    private(set) var cursor: String?
    private(set) var hasMore: Bool

    init(rows: [ReadingItem], cursor: String?, hasMore: Bool, restored: [String: String] = [:]) {
        checkpoints = restored
        self.hasMore = hasMore
        self.cursor = hasMore ? cursor : nil
        if let first = rows.first, let cursor = self.cursor { checkpoints[first.id] = cursor }
    }

    mutating func advance(_ page: ThreadHistoryPage, first: String?) throws {
        guard let cursor, !consumed.contains(cursor), page.detached != true else { throw T3Error.historyBoundary }
        if page.hasMoreHistory {
            guard let next = page.nextCursor, !next.isEmpty, next != cursor, !consumed.contains(next),
                  next == next.trimmingCharacters(in: .whitespacesAndNewlines) else { throw T3Error.historyBoundary }
            if let first { checkpoints[first] = next }
        }
        consumed.insert(cursor)
        hasMore = page.hasMoreHistory
        self.cursor = hasMore ? page.nextCursor : nil
    }

    func slice(_ rows: [ReadingItem], sequence: UInt64, limit: Int) -> TimelineSlice {
        let tail = rows.suffix(max(0, limit))
        let retained: [ReadingItem]
        let boundary: String?
        if rows.count == tail.count {
            retained = rows
            boundary = cursor
        } else if let index = tail.firstIndex(where: { checkpoints[$0.id] != nil }) {
            retained = Array(tail[index...])
            boundary = checkpoints[tail[index].id]
        } else {
            return TimelineSlice(rows: Array(tail), cursor: nil, hasMore: true, verified: false, sequence: sequence)
        }
        var available: [String: String] = [:]
        for row in retained { available[row.id] = checkpoints[row.id] }
        return TimelineSlice(rows: retained, cursor: boundary, hasMore: hasMore || retained.count < rows.count,
                             verified: true, sequence: sequence, pageCursors: available)
    }
}
