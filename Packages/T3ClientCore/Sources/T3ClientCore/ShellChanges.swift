import Foundation

enum ShellChange: Decodable, Sendable {
    case synchronized(UInt64?)
    case snapshotRequired
    case repositoryIdentities
    case snapshot(ShellSnapshot)
    case update(UInt64, Mutation)

    enum Location: String, Decodable, Sendable { case active, archive }
    enum Mutation: Sendable {
        case cursor
        case project(ProjectSummary)
        case removeProject(ProjectID)
        case thread(ThreadListing, Location)
        case removeThread(ThreadID, Location)
    }

    private enum Keys: CodingKey {
        case kind, sequence, throughSequence, snapshot, resolvedRepositoryIdentityRoots
        case project, projectId, location, thread, threadId
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        let kind = try c.decode(String.self, forKey: .kind)
        switch kind {
        case "synchronized": self = .synchronized(try c.decodeIfPresent(UInt64.self, forKey: .throughSequence))
        case "snapshot-required": self = .snapshotRequired
        case "snapshot":
            if c.contains(.resolvedRepositoryIdentityRoots) {
                _ = try c.decode([String].self, forKey: .resolvedRepositoryIdentityRoots)
                self = .repositoryIdentities
            } else {
                self = .snapshot(try c.decode(ShellSnapshot.self, forKey: .snapshot))
            }
        default:
            let sequence = try c.decode(UInt64.self, forKey: .sequence)
            let change: Mutation
            switch kind {
            case "cursor": change = .cursor
            case "project.updated": change = .project(try c.decode(ProjectSummary.self, forKey: .project))
            case "project.removed": change = .removeProject(try c.decode(ProjectID.self, forKey: .projectId))
            case "thread.updated":
                change = try .thread(c.decode(ThreadListing.self, forKey: .thread), c.decode(Location.self, forKey: .location))
            case "thread.removed":
                change = try .removeThread(c.decode(ThreadID.self, forKey: .threadId), c.decode(Location.self, forKey: .location))
            default:
                // 未请求 acceptShellDeltas。遇到稀疏补丁等新结构，重新读取完整列表。
                throw T3Error.liveProtocol
            }
            self = .update(sequence, change)
        }
    }
}

extension ShellSnapshot {
    mutating func apply(_ change: ShellChange) throws {
        switch change {
        case .synchronized(let through):
            if let through { snapshotSequence = max(snapshotSequence, through) }
        case .snapshotRequired:
            throw T3Error.liveProtocol
        case .repositoryIdentities:
            // 续订时的仓库身份补充只覆盖部分目录。当前模型不展示该字段，保留列表和回放序号。
            return
        case .snapshot(let fresh):
            if fresh.snapshotSequence >= snapshotSequence { self = fresh }
        case .update(let sequence, let update):
            guard sequence > snapshotSequence else { return }
            switch update {
            case .cursor: break
            case .project(let project):
                if let index = projects.firstIndex(where: { $0.id == project.id }) { projects[index] = project }
                else { projects.append(project) }
            case .removeProject(let id):
                projects.removeAll { $0.id == id }
                threads.removeAll { $0.projectId == id }
                archivedThreads.removeAll { $0.projectId == id }
            case .thread(let thread, let location):
                guard projects.contains(where: { $0.id == thread.projectId }) else { throw T3Error.liveProtocol }
                if location == .archive {
                    threads.removeAll { $0.id == thread.id }
                    Self.upsert(thread, into: &archivedThreads)
                } else {
                    archivedThreads.removeAll { $0.id == thread.id }
                    Self.upsert(thread, into: &threads)
                }
            case .removeThread(let id, let location):
                if location == .archive { archivedThreads.removeAll { $0.id == id } }
                else { threads.removeAll { $0.id == id } }
            }
            snapshotSequence = sequence
        }
    }

    private static func upsert(_ value: ThreadListing, into list: inout [ThreadListing]) {
        if let index = list.firstIndex(where: { $0.id == value.id }) { list[index] = value }
        else { list.insert(value, at: 0) }
    }
}
