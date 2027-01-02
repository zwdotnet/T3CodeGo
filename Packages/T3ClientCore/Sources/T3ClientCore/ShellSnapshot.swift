import Foundation

public struct ProjectSummary: Codable, Identifiable, Equatable, Sendable {
    public let id: ProjectID
    public let title: String
    public let workspaceRoot: String
    public let archivedAt: String?
    public let defaultModelSelection: ThreadListing.Model?
}

public struct ThreadListing: Codable, Identifiable, Equatable, Sendable {
    public struct PendingRequest: Codable, Equatable, Sendable {
        // 旧版侧栏缓存只保留了 kind，恢复时仍可展示等待状态。
        public let id: String?
        public let kind: String
        public let createdAt: String?
    }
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
    public let creationSource: String?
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

    /// 提供方原生子代理只供阅读。T3 委派的会话可以按实际授权继续对话。
    public var isProviderNativeSubagent: Bool {
        lineage?.relationshipToParent == "subagent" && creationSource == "provider"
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

    /// 运行中的会话始终可见。只对已完成的结果应用本机和桌面的已读记录。
    public func attention(after read: Attention?) -> Attention? {
        guard !isSubagent else { return nil }
        if isExecuting {
            let started = activityRunStartedAt ?? latestRunStartedAt
            return .running(activeRunId?.rawValue ?? latestRunId?.rawValue ?? started ?? "")
        }
        guard !waitingForInput, latestRunQuiet != true,
              status == "completed" || (status == "idle" && latestRunCompletedAt != nil) else { return nil }
        let occurredAt = latestRunCompletedAt ?? updatedAt
        let activity = Attention.completed(latestRunId?.rawValue ?? occurredAt)
        guard read != activity else { return nil }
        if let visited = lastVisitedAt.flatMap(Self.date), let event = Self.date(occurredAt),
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

    /// 按已排序的可见会话首次出现的顺序排列项目。空项目沿用快照顺序排在最后。
    public func projectsByActivity(in listedThreads: [ThreadListing]) -> [ProjectSummary] {
        var remaining = Dictionary(uniqueKeysWithValues: projects.map { ($0.id, $0) })
        var ordered = listedThreads.compactMap { remaining.removeValue(forKey: $0.projectId) }
        ordered.append(contentsOf: projects.filter { remaining[$0.id] != nil })
        return ordered
    }
}

public struct RemoteShell: Sendable {
    public let snapshot: ShellSnapshot
    public let access: SessionAccess
}

/// 官方会话链接的 ID 本身可能含有 %3A，必须先按原文查找，再尝试一次解码。
public struct ThreadLink: Sendable {
    public static let scheme = "t3-thread"
    private let written: ThreadID

    public init(_ url: URL, environment: String) throws {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == Self.scheme, parts.user == nil, parts.password == nil,
              parts.port == nil, parts.query == nil, parts.fragment == nil,
              parts.percentEncodedPath.hasPrefix("/") else { throw T3Error.invalidThreadLink }
        var path = parts.percentEncodedPath.dropFirst()
        switch parts.host {
        case "v1": break
        case "v2":
            guard let slash = path.firstIndex(of: "/"), slash != path.startIndex else { throw T3Error.invalidThreadLink }
            guard path[..<slash] == environment else { throw T3Error.otherThreadEnvironment }
            path = path[path.index(after: slash)...]
        default: throw T3Error.invalidThreadLink
        }
        guard let id = ThreadID(String(path)) else { throw T3Error.invalidThreadLink }
        written = id
    }

    public func resolve(in snapshot: ShellSnapshot) -> ThreadListing? {
        if let exact = snapshot.thread(written) { return exact }
        guard let decoded = written.rawValue.removingPercentEncoding, decoded != written.rawValue,
              let id = ThreadID(decoded) else { return nil }
        return snapshot.thread(id)
    }
}
