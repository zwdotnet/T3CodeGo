import Foundation

/// 固定打开审阅时的授权、阅读窗口与目录。刷新 Git 状态不能把旧意图带到另一个会话。
public struct ReviewTarget: Hashable, Sendable {
    public let scope: DeliveryScope
    public let windowID: UUID
    public let projectID: ProjectID
    public let projectRoot: String
    public let projectName: String
    public let worktreePath: String?
    public let branch: String?
    public var cwd: String { worktreePath ?? projectRoot }

    public init(profile: ConnectionProfile, windowID: UUID, project: ProjectSummary, thread: ThreadListing) {
        scope = DeliveryScope(profile: profile, threadId: thread.id)
        self.windowID = windowID
        projectID = project.id
        projectRoot = project.workspaceRoot
        projectName = project.title
        worktreePath = thread.worktreePath
        branch = thread.branch
    }

    func validate(_ shell: ShellSnapshot, writing: Bool) throws {
        guard let project = shell.projects.first(where: { $0.id == projectID }),
              ReviewLocation.same(project.workspaceRoot, projectRoot), let thread = shell.thread(scope.threadId),
              thread.projectId == projectID, thread.branch == branch,
              ReviewLocation.same(thread.worktreePath, worktreePath) else { throw T3Error.reviewChanged }
        if writing {
            guard project.archivedAt == nil, !thread.isSubagent,
                  shell.threads.contains(where: { $0.id == scope.threadId }) else { throw T3Error.threadUnavailable }
            guard !thread.isExecuting, !thread.waitingForInput, thread.activeRunId == nil,
                  thread.activityRunStatus != "queued" else { throw T3Error.threadBusy }
        }
    }
}

protocol ReviewTransport: Sendable {
    func reviewRPC<R: ReviewRequest>(_ request: R, target: ReviewTarget, epoch: UUID) async throws -> R.Answer
    func reviewShell(target: ReviewTarget, epoch: UUID, writing: Bool) async throws -> ShellSnapshot
}

public struct ReviewSession: Sendable {
    public let target: ReviewTarget
    let epoch: UUID
    let transport: any ReviewTransport

    func send<R: ReviewRequest>(_ request: R) async throws -> R.Answer {
        try Task.checkCancellation()
        return try await transport.reviewRPC(request, target: target, epoch: epoch)
    }

    public var primary: ReviewLocation {
        ReviewLocation(name: target.projectName, cwd: target.cwd, repositoryPath: target.projectRoot, primary: true)
    }

    public func locations() async throws -> [ReviewLocation] {
        var locations = [primary]
        let extra: [ReviewLocation]
        if let path = target.worktreePath {
            // 任务目录中的副仓库只能使用服务器映射的检出目录，不能退回原工作区。
            guard let task = try await send(ReviewTaskFolder(worktreePath: path)).taskFolder else { return locations }
            guard task.projectId == target.projectID, ReviewLocation.same(task.projectRoot, target.projectRoot),
                  ReviewLocation.same(task.projectPath, path) else { throw T3Error.reviewChanged }
            extra = task.repositories.map {
                ReviewLocation(name: $0.name, cwd: $0.worktreePath, repositoryPath: $0.repositoryPath, primary: false)
            }
        } else {
            let folders = try await send(ReviewFolders(projectId: target.projectID))
            extra = folders.folders.filter { $0.state == "git" }.map {
                ReviewLocation(name: $0.name, cwd: $0.path, repositoryPath: $0.path, primary: false)
            }
        }
        for item in extra where !locations.contains(where: { ReviewLocation.same($0.cwd, item.cwd) }) {
            locations.append(item)
        }
        return locations
    }

    public func turns() async throws -> [ReviewTurn] {
        let projection = try await send(ReviewProjection(threadId: target.scope.threadId))
        return try projection.turns(for: target)
    }

    public func sourceBranch() async throws -> String? {
        guard let path = target.worktreePath,
              let task = try await send(ReviewTaskFolder(worktreePath: path)).taskFolder,
              task.projectId == target.projectID, ReviewLocation.same(task.projectRoot, target.projectRoot),
              ReviewLocation.same(task.projectPath, path) else { return nil }
        return task.baseBranch
    }

    public func diff(_ turn: ReviewTurn, full: Bool) async throws -> ReviewPatch {
        guard turn.available, turn.number > 0 else { throw T3Error.checkpointMissing }
        let id = target.scope.threadId
        let result: CheckpointPatch
        if full {
            result = try await send(ThreadPatch(threadId: id, toTurnCount: turn.number))
        } else {
            result = try await send(TurnPatch(threadId: id, fromTurnCount: turn.number - 1, toTurnCount: turn.number))
        }
        // 范围 RPC 没有 runId。回执后再对照投影，防止另一端回滚并复用原轮次。
        let current = try await turns()
        guard current.contains(turn), !full || current.first == turn else { throw T3Error.reviewChanged }
        return try ReviewPatch(checkpoint: result, target: target, turn: turn, full: full)
    }

    func validateLocation(_ location: ReviewLocation) async throws {
        if location == primary { return }
        guard try await locations().contains(location) else { throw T3Error.reviewChanged }
    }

    public func directory(_ path: String?, in location: ReviewLocation) async throws -> ReviewDirectory {
        if let path, !ReviewLocation.relative(path) { throw T3Error.fileUnavailable }
        try await validateLocation(location)
        let result = try await send(ListReviewFiles(cwd: location.cwd, directoryPath: path))
        let prefix = path.map { $0 + "/" } ?? ""
        guard result.entries.allSatisfy({ entry in
            ReviewLocation.relative(entry.path) && entry.path == prefix + entry.name
        }) else { throw T3Error.invalidResponse }
        return result
    }

    public func downloadSource(_ path: String, in location: ReviewLocation) async throws -> ChatFileSource {
        guard ReviewLocation.relative(path) else { throw T3Error.fileUnavailable }
        try await validateLocation(location)
        let separator = location.cwd.hasSuffix("/") || location.cwd.hasSuffix("\\") ? "" : "/"
        return .computer(location.cwd + separator + path)
    }

    public func file(_ path: String, in location: ReviewLocation) async throws -> ReviewFile {
        guard ReviewLocation.relative(path) else { throw T3Error.fileUnavailable }
        try await validateLocation(location)
        let result = try await send(ReadReviewFile(cwd: location.cwd, relativePath: path))
        guard result.relativePath.utf8.elementsEqual(path.utf8), result.byteLength >= 0 else { throw T3Error.reviewChanged }
        return result
    }

    public func workingDiff(_ file: GitStatus.Change, in repository: ReviewRepository) async throws -> ReviewPatch {
        guard repository.target == target, repository.status.workingTree.files.contains(file),
              ReviewLocation.same(repository.status.workingTree.rootPath, repository.location.cwd),
              ReviewLocation.relative(file.path) else { throw T3Error.reviewChanged }
        try await validateLocation(repository.location)
        let cwd = repository.location.cwd
        let result = try await send(WorkingPatch(cwd: cwd, file: .init(path: file.path, previousPath: nil)))
        let after = try await send(RefreshGit(cwd: cwd, localOnly: true))
        guard repository.status.matches(after) else { throw T3Error.reviewChanged }
        return try ReviewPatch(working: result, cwd: cwd, path: file.path)
    }
}
