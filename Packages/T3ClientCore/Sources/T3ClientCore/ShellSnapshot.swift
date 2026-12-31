import Foundation

public struct ProjectSummary: Codable, Identifiable, Equatable, Sendable {
    public let id: ProjectID
    public let title: String
    public let workspaceRoot: String
    public let archivedAt: String?
    public let defaultModelSelection: ThreadListing.Model?
}

public struct ThreadListing: Codable, Identifiable, Equatable, Sendable {
    public struct PendingRequest: Codable, Equatable, Sendable { public let kind: String }
    public struct Lineage: Codable, Equatable, Sendable {
        public let relationshipToParent: String?
        public let parentThreadId: ThreadID?
    }
    public struct Delegation: Codable, Equatable, Sendable {
        public let environmentId: String?
        public let threadId: ThreadID?
    }

    public let lineage: Lineage?
    public let delegatedFrom: Delegation?
    public let id: ThreadID
    public let projectId: ProjectID
    public let title: String
    public let worktreePath: String?
    public let branch: String?
    public let status: String
    public let modelSelection: Model?
    public let runtimeMode: String?
    public let interactionMode: String?
    public let activeProviderThreadId: String?
    public let activeRunId: RunID?
    public let latestRunId: RunID?
    let latestRunStartedAt: String?
    let latestRunCompletedAt: String?
    let latestRunQuiet: Bool?
    let activityRunStartedAt: String?
    let lastVisitedAt: String?
    public let activityRunStatus: String?
    public let pendingRuntimeRequest: PendingRequest?
    public let updatedAt: String

    /// 对齐 T3 的 isDelegatedAppThread。普通 fork 也有父线程，仍是用户会话。
    public var isSubagent: Bool {
        lineage?.relationshipToParent == "subagent" || delegatedFrom != nil
    }

    public var waitingForInput: Bool {
        pendingRuntimeRequest != nil || (activityRunStatus ?? status) == "waiting"
    }

    public var isExecuting: Bool {
        if waitingForInput { return false }
        switch activityRunStatus ?? status {
        case "preparing", "starting", "running": return true
        case "idle": return activeRunId != nil
        default: return false
        }
    }

    private static func date(_ value: String) -> Date? {
        let format = Date.ISO8601FormatStyle(includingFractionalSeconds: value.contains("."))
        return try? format.parse(value)
    }

    public var updatedDate: Date? { Self.date(updatedAt) }

    public enum Attention: Codable, Equatable, Sendable {
        case running(String)
        case completed(String)
    }

    /// 运行进度会不断改变 updatedAt。按运行和阶段区分已读，完成后只再提醒一次。
    public func attention(after read: Attention?) -> Attention? {
        guard !isSubagent else { return nil }
        let activity: Attention
        let occurredAt: String?
        if isExecuting {
            occurredAt = activityRunStartedAt ?? latestRunStartedAt
            activity = .running(activeRunId?.rawValue ?? latestRunId?.rawValue ?? occurredAt ?? "")
        } else {
            guard !waitingForInput, latestRunQuiet != true,
                  status == "completed" || (status == "idle" && latestRunCompletedAt != nil) else { return nil }
            occurredAt = latestRunCompletedAt ?? updatedAt
            activity = .completed(latestRunId?.rawValue ?? latestRunCompletedAt ?? updatedAt)
        }
        guard read != activity else { return nil }
        if let visited = lastVisitedAt.flatMap(Self.date), let event = occurredAt.flatMap(Self.date),
           visited >= event { return nil }
        return activity
    }

    public func parentID(in environment: String) -> ThreadID? {
        guard isSubagent else { return nil }
        if let source = delegatedFrom {
            return source.environmentId == environment ? source.threadId : nil
        }
        return lineage?.parentThreadId
    }
}

public struct ShellSnapshot: Codable, Equatable, Sendable {
    public internal(set) var snapshotSequence: UInt64
    public internal(set) var projects: [ProjectSummary]
    public internal(set) var threads: [ThreadListing]
    public internal(set) var archivedThreads: [ThreadListing]

    private enum CodingKeys: CodingKey { case snapshotSequence, projects, threads, archivedThreads }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        snapshotSequence = try fields.decode(UInt64.self, forKey: .snapshotSequence)
        projects = try fields.decode([ProjectSummary].self, forKey: .projects)
        threads = try fields.decode([ThreadListing].self, forKey: .threads)
        archivedThreads = try fields.decode([ThreadListing].self, forKey: .archivedThreads)
        let projectIDs = Set(projects.map(\.id))
        let all = threads + archivedThreads
        guard projectIDs.count == projects.count, Set(all.map(\.id)).count == all.count,
              all.allSatisfy({ projectIDs.contains($0.projectId) }) else {
            throw DecodingError.dataCorruptedError(forKey: .threads, in: fields,
                                                   debugDescription: "项目或线程 ID 重复，或找不到所属项目")
        }
    }

    public func thread(_ id: ThreadID) -> ThreadListing? {
        threads.first { $0.id == id } ?? archivedThreads.first { $0.id == id }
    }

    /// 抽屉、搜索和恢复选中项共用此顺序，时间相同的行保留快照顺序。
    public func listedThreads(archived: Bool) -> [ThreadListing] {
        let visible = (archived ? archivedThreads : threads).filter { !$0.isSubagent }
        let rows = visible.map { (thread: $0, running: !archived && $0.isExecuting, date: $0.updatedDate ?? .distantPast) }
        return rows.sorted { lhs, rhs in
            if lhs.running != rhs.running { return lhs.running }
            return lhs.date > rhs.date
        }.map(\.thread)
    }
}

public struct RemoteShell: Sendable {
    public let snapshot: ShellSnapshot
    public let access: SessionAccess
}
