import Foundation

// 审阅沿用同一条 Effect RPC 连接。按请求类型解码，避免把辅助回包当成编排序号。
protocol ReviewAnswer: Decodable, Sendable {}

protocol ReviewRequest: RPCPayload {
    associatedtype Answer: ReviewAnswer
    static var permission: ReviewPermission { get }
    static var rejection: T3Error { get }
}

extension ReviewRequest {
    static var rejection: T3Error { .commandRejected }

    static func decodeAnswer(_ decoder: Decoder) throws -> any ReviewAnswer {
        try Answer(from: decoder)
    }
}

enum ReviewPermission {
    case read, files, git, binding

    var denied: T3Error {
        switch self {
        case .read: return .readDenied
        case .files: return .fileReadDenied
        case .git: return .gitDenied
        case .binding: return .operateDenied
        }
    }

    func check(_ access: SessionAccess) throws {
        switch self {
        case .read: break
        case .files: guard access.canReadFiles else { throw T3Error.fileReadDenied }
        case .git, .binding:
            guard access.canOperate else { throw T3Error.operateDenied }
            guard access.canWriteGit else { throw T3Error.gitDenied }
        }
    }
}

struct ReviewProjection: ReviewRequest {
    static let method = "orchestration.getThreadProjection"
    static let permission = ReviewPermission.read
    let threadId: ThreadID
    let fields = ["runs", "checkpoints"]
    let omitCheckpointFiles = true

    struct Answer: ReviewAnswer {
        let thread: ThreadSummary
        let runs: [ThreadRun]
        let checkpoints: [Checkpoint]
    }

    struct Checkpoint: Decodable, Sendable {
        let threadId: ThreadID
        let runId: RunID?
        let appRunOrdinal: Int?
        let status: String
    }
}

struct TurnPatch: ReviewRequest {
    typealias Answer = CheckpointPatch
    static let method = "orchestration.getTurnDiff"
    static let permission = ReviewPermission.read
    static let rejection = T3Error.checkpointMissing
    let threadId: ThreadID
    let fromTurnCount: Int
    let toTurnCount: Int
    let ignoreWhitespace = false
}

struct ThreadPatch: ReviewRequest {
    typealias Answer = CheckpointPatch
    static let method = "orchestration.getFullThreadDiff"
    static let permission = ReviewPermission.read
    static let rejection = T3Error.checkpointMissing
    let threadId: ThreadID
    let toTurnCount: Int
    let ignoreWhitespace = false
}

struct CheckpointPatch: ReviewAnswer {
    struct Repository: Decodable, Sendable {
        let name: String
        let repositoryPath: String
        let diff: String
    }
    let threadId: ThreadID
    let fromTurnCount: Int
    let toTurnCount: Int
    let diff: String
    let repositories: [Repository]?
}

struct ReviewFolders: ReviewRequest {
    static let method = "workspace.listFolders"
    static let permission = ReviewPermission.files
    let projectId: ProjectID

    struct Answer: ReviewAnswer {
        let folders: [Folder]
    }
    struct Folder: Decodable, Sendable {
        let name: String
        let path: String
        let state: String
    }
}

struct ReviewTaskFolder: ReviewRequest {
    static let method = "workspace.taskFolder"
    static let permission = ReviewPermission.files
    let worktreePath: String

    struct Answer: ReviewAnswer {
        let taskFolder: Folder?
    }
    struct Folder: Decodable, Sendable {
        let projectId: ProjectID
        let projectRoot: String
        let projectPath: String
        let baseBranch: String?
        let repositories: [Repository]
    }
    struct Repository: Decodable, Sendable {
        let name: String
        let repositoryPath: String
        let worktreePath: String
    }
}

struct ListReviewFiles: ReviewRequest {
    typealias Answer = ReviewDirectory
    static let method = "projects.listEntries"
    static let permission = ReviewPermission.files
    static let rejection = T3Error.fileUnavailable
    let cwd: String
    let directoryPath: String?
}

struct ReadReviewFile: ReviewRequest {
    typealias Answer = ReviewFile
    static let method = "projects.readFile"
    static let permission = ReviewPermission.files
    static let rejection = T3Error.fileUnavailable
    let cwd: String
    let relativePath: String
}

struct RefreshGit: ReviewRequest {
    typealias Answer = GitStatus
    static let method = "vcs.refreshStatus"
    static let permission = ReviewPermission.read
    let cwd: String
    let localOnly: Bool
}

struct ListGitRefs: ReviewRequest {
    static let method = "vcs.listRefs"
    static let permission = ReviewPermission.read
    let cwd: String
    let cursor: Int
    let limit = 100
    let refKind = "all"
    let includeMatchingRemoteRefs = true
    let refresh: Bool

    init(cwd: String, cursor: Int) {
        self.cwd = cwd
        self.cursor = cursor
        refresh = cursor == 0
    }

    struct Answer: ReviewAnswer {
        let isRepo: Bool
        let isAtRepositoryRoot: Bool?
        let refs: [GitRef]
        let totalCount: Int
        let nextCursor: Int?
    }
}

struct WorkingPatch: ReviewRequest {
    static let method = "review.getDiffPreview"
    static let permission = ReviewPermission.files
    let cwd: String
    let sourceKind = "working-tree"
    let ignoreWhitespace = false
    let file: File

    struct File: Encodable, Sendable {
        let path: String
        let sourceKind = "working-tree"
        let previousPath: String?

        func encode(to encoder: Encoder) throws {
            var data = encoder.container(keyedBy: CodingKeys.self)
            try data.encode(path, forKey: .path)
            try data.encode(sourceKind, forKey: .sourceKind)
            try data.encode(previousPath, forKey: .previousPath)
        }
        private enum CodingKeys: CodingKey { case path, sourceKind, previousPath }
    }

    struct Answer: ReviewAnswer {
        let cwd: String
        let sources: [Source]
        let incomplete: Bool?
    }
    struct Source: Decodable, Sendable {
        let kind: String
        let diff: String
        let truncated: Bool
    }
}

struct CheckoutBranch: ReviewRequest {
    static let method = "vcs.switchRef"
    static let permission = ReviewPermission.git
    let cwd: String
    let refName: String
    struct Answer: ReviewAnswer { let refName: String? }
}

struct CreateWorktree: ReviewRequest {
    static let method = "vcs.createWorktree"
    static let permission = ReviewPermission.git
    let cwd: String
    let refName: String
    let newRefName: String

    // 官方 WS 层只接受显式 null。由电脑在受管理目录创建，回包后再核对真实路径。
    private enum CodingKeys: CodingKey { case cwd, refName, newRefName, baseRefName, path }
    func encode(to encoder: Encoder) throws {
        var data = encoder.container(keyedBy: CodingKeys.self)
        try data.encode(cwd, forKey: .cwd)
        try data.encode(refName, forKey: .refName)
        try data.encode(refName, forKey: .baseRefName)
        try data.encode(newRefName, forKey: .newRefName)
        try data.encodeNil(forKey: .path)
    }
    struct Answer: ReviewAnswer { let worktree: Checkout }
    struct Checkout: Decodable, Sendable {
        let path: String
        let refName: String
    }
}

struct WorktreeThreads: ReviewRequest {
    static let method = "orchestration.getWorktreeThreadIds"
    static let permission = ReviewPermission.read
    let worktreePath: String
    struct Answer: ReviewAnswer { let threadIds: [ThreadID] }
}

struct BindWorkspace: ReviewRequest {
    static let method = MessageDispatch.method
    static let permission = ReviewPermission.binding
    let commandId = CommandID(UUID().uuidString)!
    let target: ReviewTarget
    let branch: String
    let worktreePath: String?

    private enum CodingKeys: CodingKey {
        case type, commandId, threadId, branch, worktreePath, expectedWorktreePath, expectedBranch
    }
    func encode(to encoder: Encoder) throws {
        var data = encoder.container(keyedBy: CodingKeys.self)
        try data.encode("thread.metadata.update", forKey: .type)
        try data.encode(commandId, forKey: .commandId)
        try data.encode(target.scope.threadId, forKey: .threadId)
        try data.encode(branch, forKey: .branch)
        try data.encode(worktreePath, forKey: .worktreePath)
        try data.encode(target.worktreePath, forKey: .expectedWorktreePath)
        try data.encode(target.branch, forKey: .expectedBranch)
    }
    struct Answer: ReviewAnswer { let sequence: UInt64 }
}
