import Foundation
import SwiftUI
import T3ClientCore

@MainActor
final class ReviewStore: ObservableObject {
    enum Tab: String, CaseIterable { case diff = "差异", files = "文件", git = "Git", worktrees = "工作树" }
    enum Detail: Identifiable {
        case patch(ReviewPatch.File)
        case file(ReviewLocation, String)
        case working(ReviewRepository, GitStatus.Change)
        case confirmation(ReviewPlan)
        var id: String {
            switch self {
            case .patch(let file): return "patch-\(file.id)"
            case .file(_, let path): return "file-" + path
            case .working(_, let change): return "working-" + change.path
            case .confirmation(let plan): return plan.id.uuidString
            }
        }
    }

    @Published private(set) var client: ReviewSession?
    @Published private(set) var tab = Tab.diff
    @Published private(set) var locations: [ReviewLocation] = []
    @Published private(set) var location: ReviewLocation?
    @Published private(set) var turns: [ReviewTurn] = []
    @Published private(set) var selected: ReviewTurn?
    @Published private(set) var full = false
    @Published private(set) var patch: ReviewPatch?
    @Published private(set) var directory: ReviewDirectory?
    @Published private(set) var path: String?
    @Published private(set) var repository: ReviewRepository?
    @Published private(set) var sourceBranch: String?
    @Published private(set) var busy = false
    @Published private(set) var writing = false
    @Published private(set) var error: String?
    @Published private(set) var notice: String?
    @Published var detail: Detail?
    @Published var branch = ""
    @Published var base: GitRef?
    private var request: Task<Void, Never>?
    private var revision = UUID()
    private var refreshingFolders = true
    private var uncertainBranch: String?

    private func originKey(_ client: ReviewSession) -> String {
        "review.origins." + client.target.scope.connectionId.uuidString
    }

    func createdFrom(_ ref: GitRef) -> String? {
        guard let client, let path = ref.worktreePath,
              let entry = UserDefaults.standard.dictionary(forKey: originKey(client))?[path] as? [String: String],
              entry["branch"] == ref.name, entry["root"] == client.target.projectRoot else { return nil }
        return entry["base"]
    }

    var up: String? {
        guard let path, let slash = path.lastIndex(of: "/") else { return nil }
        return String(path[..<slash])
    }

    func open(_ workspace: WorkspaceStore) {
        guard !writing else { return }
        request?.cancel()
        if case .confirmation = detail { notice = T3Error.reviewChanged.localizedDescription }
        detail = nil
        let previous = client?.target
        client = nil
        location = nil
        locations = []
        turns = []
        selected = nil
        path = nil
        base = nil
        clearResults()
        refreshingFolders = true
        guard let target = workspace.reviewTarget else {
            busy = false
            error = "等待电脑重新连接并同步会话。"
            return
        }
        if let previous, previous.scope != target.scope {
            branch = ""
            uncertainBranch = nil
            notice = nil
        }
        run {
            let client = try await workspace.openReview(target)
            try Task.checkCancellation()
            self.client = client
            self.location = client.primary
            self.locations = [client.primary]
            try await self.load(client, canReadFiles: workspace.access?.canReadFiles == true)
        }
    }

    func stop() { request?.cancel() }

    func changeTab(_ next: Tab, workspace: WorkspaceStore) {
        guard !writing, next != tab else { return }
        tab = next
        if next == .worktrees { location = client?.primary }
        reload(workspace)
    }

    func select(_ location: ReviewLocation, workspace: WorkspaceStore) {
        self.location = location
        path = nil
        reload(workspace)
    }

    func browse(_ path: String?, workspace: WorkspaceStore) {
        self.path = path
        reload(workspace)
    }

    func choose(_ turn: ReviewTurn?, workspace: WorkspaceStore) {
        full = turn == nil
        selected = turn ?? turns.first
        reload(workspace)
    }

    func reload(_ workspace: WorkspaceStore, refresh: Bool = false) {
        guard !writing else { return }
        guard let client, workspace.reviewTarget == client.target else { open(workspace); return }
        if refresh {
            refreshingFolders = true
            turns = []
            notice = nil
        }
        clearResults()
        run {
            try await self.load(client, canReadFiles: workspace.access?.canReadFiles == true)
            if refresh, let repo = self.repository, repo.location.primary, repo.verified,
               let name = self.uncertainBranch {
                self.uncertainBranch = nil
                self.notice = repo.refs.contains { $0.name == name }
                    ? "已找到同名分支，请核对工作树目录。" : "电脑尚未列出该分支，请确认原操作已结束再重试。"
            }
        }
    }

    private func clearResults() {
        error = nil
        patch = nil
        directory = nil
        repository = nil
        sourceBranch = nil
    }

    private func run(_ operation: @escaping @MainActor () async throws -> Void) {
        request?.cancel()
        revision = UUID()
        busy = true
        error = nil
        request = Task { [weak self] in
            defer { if !Task.isCancelled { self?.busy = false } }
            do { try await operation() }
            catch { if !Task.isCancelled { self?.error = error.localizedDescription } }
        }
    }

    private func load(_ client: ReviewSession, canReadFiles: Bool) async throws {
        if refreshingFolders && canReadFiles {
            do {
                let fresh = try await client.locations()
                try Task.checkCancellation()
                locations = fresh
                if !fresh.contains(where: { $0 == location }) {
                    location = client.primary
                    path = nil
                }
                refreshingFolders = false
            } catch {
                try Task.checkCancellation()
                locations = [client.primary]
                location = client.primary
                self.error = "无法核对其他仓库。" + error.localizedDescription
            }
        }
        try Task.checkCancellation()
        guard let location else { throw T3Error.reviewChanged }
        switch tab {
        case .diff:
            if turns.isEmpty {
                let list = try await client.turns()
                try Task.checkCancellation()
                turns = list
                selected = full ? list.first : list.first { $0.id == selected?.id } ?? list.first
            }
            guard let selected else { return }
            let result = try await client.diff(selected, full: full)
            try Task.checkCancellation()
            patch = result
        case .files:
            guard canReadFiles else { throw T3Error.fileReadDenied }
            let result = try await client.directory(path, in: location)
            try Task.checkCancellation()
            directory = result
        case .git, .worktrees:
            let repo = try await client.repository(location)
            if tab == .worktrees, canReadFiles, client.target.worktreePath != nil {
                let origin = try? await client.sourceBranch()
                try Task.checkCancellation()
                sourceBranch = origin
            }
            try Task.checkCancellation()
            update(repo)
        }
    }

    private func update(_ repo: ReviewRepository) {
        repository = repo
        if let base, repo.refs.contains(base) { return }
        base = repo.current
    }

    // 停留在 Git 页时跟随桌面检出。确认页保持原目标，提交时由核心重新核对。
    func followDesktop() async {
        while !Task.isCancelled {
            do { try await Task.sleep(nanoseconds: 15_000_000_000) } catch { return }
            guard !busy, !writing, detail == nil, let client, let repository else { continue }
            let version = revision
            do {
                let latest = try await client.repository(repository.location)
                guard !Task.isCancelled, version == revision, !busy, !writing, detail == nil, self.client?.target == client.target,
                      self.repository?.location == repository.location else { continue }
                if latest.status != repository.status || latest.refs != repository.refs { update(latest) }
            } catch {
                if !Task.isCancelled, version == revision, !busy, !writing, detail == nil,
                   self.repository?.location == repository.location {
                    self.repository = nil
                    self.error = error.localizedDescription
                }
            }
        }
    }

    func propose(_ action: ReviewAction) {
        guard !busy, !writing, let client, let repository else { return }
        if case .create(_, let name) = action, name == uncertainBranch {
            error = "上次创建回执丢失。请先核对电脑的分支和工作树，再刷新列表。"
            return
        }
        run {
            let plan = try await client.prepare(action, in: repository)
            try Task.checkCancellation()
            self.detail = .confirmation(plan)
        }
    }

    func confirm(_ plan: ReviewPlan, workspace: WorkspaceStore) {
        guard !writing, !busy, case .confirmation(let current) = detail, current.id == plan.id,
              workspace.reviewTarget == client?.target else { return }
        writing = true
        notice = nil
        Task {
            let scope = client?.target.scope
            var message: String
            do {
                switch try await workspace.applyReview(plan) {
                case .created(let name, let path):
                    if case .create(let source, _) = plan.action, let client, workspace.reviewTarget == client.target {
                        let key = originKey(client)
                        var entries = UserDefaults.standard.dictionary(forKey: key) ?? [:]
                        entries[path] = ["base": source.name, "branch": name, "root": client.target.projectRoot]
                        UserDefaults.standard.set(entries, forKey: key)
                    }
                    branch = ""
                    message = "已创建 \(name) · \(path)\n请在下方选择该工作树，确认绑定本会话。"
                case .switched(let name, let path):
                    message = "已核对 \(name) · \(path)"
                }
            } catch {
                if error as? T3Error == .worktreeUnconfirmed { uncertainBranch = plan.branch }
                if case .create = plan.action, error as? T3Error == .commandRejected {
                    message = "电脑拒绝创建。请核对来源分支、同名工作树和电脑目录权限，再重试。"
                } else { message = error.localizedDescription }
            }
            detail = nil
            writing = false
            if scope == workspace.reviewTarget?.scope { notice = message }
            open(workspace)
        }
    }
}
