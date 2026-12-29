import Foundation

public struct ProjectSummary: Codable, Identifiable, Equatable, Sendable {
    public let id: ProjectID
    public let title: String
    public let workspaceRoot: String
    public let archivedAt: String?
}

public struct ThreadListing: Codable, Identifiable, Equatable, Sendable {
    public struct PendingRequest: Codable, Equatable, Sendable { public let kind: String }
    public struct Model: Codable, Equatable, Sendable { public let model: String }
    public let id: ThreadID
    public let projectId: ProjectID
    public let title: String
    public let worktreePath: String?
    public let branch: String?
    public let status: String
    public let modelSelection: Model?
    public let activeRunId: RunID?
    public let activityRunStatus: String?
    public let pendingRuntimeRequest: PendingRequest?
    public let updatedAt: String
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
}

public struct RemoteShell: Sendable {
    public let snapshot: ShellSnapshot
    public let access: SessionAccess
}
