import Foundation

public struct GitStatus: ReviewAnswer, Equatable {
    public struct Change: Decodable, Equatable, Identifiable, Sendable {
        public let path: String
        public let insertions: Int
        public let deletions: Int
        public var id: String { path }
    }
    public struct Changes: Decodable, Equatable, Sendable {
        public let rootPath: String?
        public let files: [Change]
        public let fileCount: Int?
        let filesDigest: String?
        public let filesOmitted: Bool?
        public let insertions: Int
        public let deletions: Int
    }
    public let isRepo: Bool
    public let refName: String?
    public let headSha: String?
    public let hasWorkingTreeChanges: Bool
    public let workingTree: Changes
    public let aheadCount: Int
    public let behindCount: Int
    public let hasUpstream: Bool
    let refsDigest: String?

    public var dirty: Bool {
        hasWorkingTreeChanges || !workingTree.files.isEmpty || (workingTree.fileCount ?? 0) > 0 ||
            workingTree.filesOmitted == true || workingTree.insertions != 0 || workingTree.deletions != 0
    }

    func matches(_ other: GitStatus) -> Bool {
        isRepo == other.isRepo && refName == other.refName && headSha == other.headSha &&
            refsDigest == other.refsDigest && workingTree == other.workingTree &&
            hasWorkingTreeChanges == other.hasWorkingTreeChanges
    }
}

public struct GitRef: Decodable, Equatable, Identifiable, Sendable {
    public let name: String
    public let isRemote: Bool?
    public let remoteName: String?
    let upstreamRef: String?
    public let current: Bool
    public let isDefault: Bool
    public let worktreePath: String?
    public var id: String { (isRemote == true ? "remote/" : "local/") + name }

    static func valid(_ name: String) -> Bool {
        guard !name.isEmpty, !name.hasPrefix("-"), !name.hasSuffix("."), name != "@",
              name.uppercased() != "HEAD", !name.contains(".."), !name.contains("@{"),
              name.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil,
              !name.contains(where: { "~^:?*[\\".contains($0) }) else { return false }
        return name.split(separator: "/", omittingEmptySubsequences: false).allSatisfy {
            !$0.isEmpty && !$0.hasPrefix(".") && !$0.hasSuffix(".lock")
        }
    }
}

public struct ReviewRepository: Sendable {
    let target: ReviewTarget
    public let location: ReviewLocation
    public let status: GitStatus
    public let refs: [GitRef]
    let atRoot: Bool
    public var local: [GitRef] { refs.filter { $0.isRemote != true } }
    public var checkouts: [GitRef] { local.filter { $0.worktreePath != nil } }
    public var current: GitRef? { local.first(where: \.current) }
    public var branchMismatch: Bool {
        location.primary && target.branch != nil && target.branch != status.refName
    }
    public var verified: Bool {
        guard status.isRepo, atRoot, let current, current.name == status.refName,
              GitRef.valid(current.name), status.headSha?.isEmpty == false, status.refsDigest?.isEmpty == false,
              ReviewLocation.same(status.workingTree.rootPath, location.cwd),
              ReviewLocation.same(current.worktreePath, location.cwd) else { return false }
        return true
    }

    func matches(_ other: ReviewRepository) -> Bool {
        location == other.location && status.matches(other.status) && atRoot == other.atRoot &&
            refs.sorted { $0.id < $1.id } == other.refs.sorted { $0.id < $1.id }
    }

    func checkoutName(for ref: GitRef) throws -> String {
        guard refs.contains(ref), !ref.current, GitRef.valid(ref.name) else { throw T3Error.reviewChanged }
        guard ref.worktreePath == nil else { throw T3Error.branchOccupied }
        guard ref.isRemote == true else { return ref.name }
        guard let remote = ref.remoteName, ref.name.hasPrefix(remote + "/"),
              !local.contains(where: { $0.name == ref.name }) else { throw T3Error.reviewChanged }
        let tracking = local.filter { $0.upstreamRef == "refs/remotes/" + ref.name }
        if let existing = tracking.first {
            guard tracking.count == 1, existing.worktreePath == nil else { throw T3Error.branchOccupied }
            return existing.name
        }
        let name = String(ref.name.dropFirst(remote.count + 1))
        guard GitRef.valid(name), !local.contains(where: { $0.name == name }) else { throw T3Error.invalidBranch }
        return name
    }
}

public enum ReviewAction: Sendable {
    case checkout(GitRef)
    case create(base: GitRef, name: String)
    case bind(GitRef)
}

public struct ReviewPlan: Sendable, Identifiable {
    public let id = UUID()
    public let repository: ReviewRepository
    public let action: ReviewAction
    public let branch: String
    public let path: String?
    public let companions: [ReviewRepository]
    public let existingThreads: Int
    let destination: GitStatus?
    let epoch: UUID
}

public enum ReviewResult: Sendable {
    case created(branch: String, path: String)
    case switched(branch: String, path: String)
}

extension ReviewSession {
    public func repository(_ location: ReviewLocation) async throws -> ReviewRepository {
        try await validateLocation(location)
        let status = try await send(RefreshGit(cwd: location.cwd, localOnly: true))
        var refs: [GitRef] = []
        var atRoot = false
        if status.isRepo {
            var cursor = 0
            var total: Int?
            var seen = Set<String>()
            while true {
                let page = try await send(ListGitRefs(cwd: location.cwd, cursor: cursor))
                guard page.isRepo, total == nil || total == page.totalCount,
                      page.refs.allSatisfy({ seen.insert($0.id).inserted }) else { throw T3Error.reviewChanged }
                total = page.totalCount
                if cursor == 0 { atRoot = page.isAtRepositoryRoot == true }
                refs.append(contentsOf: page.refs)
                guard let next = page.nextCursor else { break }
                guard next > cursor, !page.refs.isEmpty, next <= page.totalCount else { throw T3Error.invalidResponse }
                cursor = next
            }
            guard refs.count == total, refs.filter(\.current).count <= 1 else { throw T3Error.reviewChanged }
        }
        return ReviewRepository(target: target, location: location, status: status, refs: refs, atRoot: atRoot)
    }

    /// 确认页只接收从服务端列举的仓库与分支。第二次调用重新构造相同的意图并逐一比对。
    public func prepare(_ action: ReviewAction, in repository: ReviewRepository) async throws -> ReviewPlan {
        guard repository.target == target, repository.verified else { throw T3Error.reviewChanged }
        let location = repository.location
        var companions: [ReviewRepository] = []
        var destination: GitStatus?
        let branch: String
        let path: String?
        var count = 0
        switch action {
        case .checkout(let ref):
            guard !repository.branchMismatch else { throw T3Error.reviewChanged }
            guard !repository.status.dirty else { throw T3Error.dirtyCheckout }
            branch = try repository.checkoutName(for: ref)
            path = location.cwd
        case .create(let base, let name):
            guard location.primary, target.worktreePath == nil, !repository.branchMismatch,
                  repository.refs.contains(base), GitRef.valid(base.name) else { throw T3Error.reviewChanged }
            guard GitRef.valid(name), !repository.refs.contains(where: { $0.name == name }),
                  !repository.refs.contains(where: { $0.name == base.name && $0.id != base.id }) else {
                throw T3Error.invalidBranch
            }
            // 多仓库项目会由官方主机一起建立任务目录，确认时列明全部受影响的检出。
            for folder in try await locations() where !folder.primary {
                let companion = try await self.repository(folder)
                guard companion.verified, !companion.local.contains(where: { $0.name == name }) else {
                    throw T3Error.reviewChanged
                }
                companions.append(companion)
            }
            branch = name
            path = nil
        case .bind(let ref):
            guard location.primary, repository.checkouts.contains(ref), let directory = ref.worktreePath,
                  GitRef.valid(ref.name) else { throw T3Error.reviewChanged }
            let status = try await send(RefreshGit(cwd: directory, localOnly: true))
            guard status.isRepo, status.refName == ref.name, status.headSha != nil,
                  ReviewLocation.same(status.workingTree.rootPath, directory) else { throw T3Error.reviewChanged }
            if !ref.current && status.dirty { throw T3Error.dirtyCheckout }
            let owners = try await send(WorktreeThreads(worktreePath: directory))
            count = owners.threadIds.filter { $0 != target.scope.threadId }.count
            destination = status
            path = directory
            branch = ref.name
        }
        return ReviewPlan(repository: repository, action: action, branch: branch, path: path,
                          companions: companions, existingThreads: count, destination: destination, epoch: epoch)
    }

    private func checkWrite() async throws {
        let shell = try await transport.reviewShell(target: target, epoch: epoch, writing: true)
        try target.validate(shell, writing: true)
        let projection = try await send(ReviewProjection(threadId: target.scope.threadId))
        guard projection.thread.id == target.scope.threadId, projection.thread.projectId == target.projectID,
              projection.thread.branch == target.branch, projection.thread.worktreePath == target.worktreePath else {
            throw T3Error.reviewChanged
        }
        guard projection.runs.allSatisfy({ $0.threadId == target.scope.threadId }) else { throw T3Error.reviewChanged }
        guard !projection.runs.contains(where: \.active) else { throw T3Error.threadBusy }
    }

    func execute(_ plan: ReviewPlan) async throws -> ReviewResult {
        guard plan.epoch == epoch, plan.repository.target == target else { throw T3Error.reviewChanged }
        try await checkWrite()
        let fresh = try await repository(plan.repository.location)
        guard plan.repository.matches(fresh) else { throw T3Error.reviewChanged }
        let checked = try await prepare(plan.action, in: fresh)
        guard checked.branch == plan.branch, checked.path == plan.path,
              checked.existingThreads == plan.existingThreads,
              checked.destination == plan.destination,
              checked.companions.elementsEqual(plan.companions, by: { $0.matches($1) }) else {
            throw T3Error.reviewChanged
        }
        let cwd = fresh.location.cwd
        // 分支可能分页，多仓库核对也需要时间。紧贴提交再读本地 HEAD、引用摘要和未提交状态。
        let finalStatus = try await send(RefreshGit(cwd: cwd, localOnly: true))
        guard fresh.status.matches(finalStatus) else { throw T3Error.reviewChanged }
        let destination: GitStatus
        switch plan.action {
        case .create(let base, let name):
            let create = CreateWorktree(cwd: cwd, refName: base.name, newRefName: name)
            do {
                let receipt = try await send(create)
                let after = try await repository(fresh.location)
                guard receipt.worktree.refName == name, let ref = after.checkouts.first(where: { $0.name == name }),
                      let path = ref.worktreePath, ReviewLocation.same(path, receipt.worktree.path),
                      !ReviewLocation.same(path, cwd) else { throw T3Error.worktreeUnconfirmed }
                let actual = try await send(RefreshGit(cwd: path, localOnly: true))
                guard actual.refName == name, ReviewLocation.same(actual.workingTree.rootPath, path) else {
                    throw T3Error.worktreeUnconfirmed
                }
                return .created(branch: name, path: path)
            } catch T3Error.commandRejected { throw T3Error.commandRejected }
            catch T3Error.gitDenied { throw T3Error.gitDenied }
            catch { throw T3Error.worktreeUnconfirmed }
        case .checkout(let ref):
            do {
                let receipt = try await send(CheckoutBranch(cwd: cwd, refName: ref.name))
                let after = try await repository(fresh.location)
                guard receipt.refName == plan.branch, after.verified, after.status.refName == plan.branch,
                      !after.status.dirty else { throw T3Error.gitUnconfirmed }
                destination = after.status
            } catch T3Error.gitDenied { throw T3Error.gitDenied }
            catch { throw T3Error.gitUnconfirmed }
            if !fresh.location.primary { return .switched(branch: plan.branch, path: cwd) }
            // checkout 和线程元数据是两个独立提交。中间失权或桌面先切换时，保留电脑实际结果。
            do { try await checkWrite() } catch { throw T3Error.bindingUnconfirmed }
        case .bind:
            guard let verified = plan.destination else { throw T3Error.reviewChanged }
            destination = verified
        }
        guard let path = plan.path else { throw T3Error.reviewChanged }
        let binding = ReviewLocation.same(path, target.projectRoot) ? nil : path
        let command = BindWorkspace(target: target, branch: plan.branch, worktreePath: binding)
        do {
            let status = try await send(RefreshGit(cwd: path, localOnly: true))
            guard status.refName == plan.branch, ReviewLocation.same(status.workingTree.rootPath, path),
                  destination.matches(status) else { throw T3Error.reviewChanged }
            _ = try await send(command)
            let result = try await transport.reviewShell(target: target, epoch: epoch, writing: false)
            guard let updated = result.thread(target.scope.threadId), updated.projectId == target.projectID,
                  updated.branch == plan.branch, ReviewLocation.same(updated.worktreePath, binding) else {
                throw T3Error.bindingUnconfirmed
            }
            return .switched(branch: plan.branch, path: path)
        } catch T3Error.reviewChanged { throw T3Error.reviewChanged }
        catch T3Error.gitDenied { throw T3Error.gitDenied }
        catch { throw T3Error.bindingUnconfirmed }
    }
}
