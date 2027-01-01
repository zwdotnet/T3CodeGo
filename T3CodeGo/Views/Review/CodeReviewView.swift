import AgentAppCore
import SwiftUI
import T3ClientCore

@MainActor
struct CodeReviewView: View {
    @ObservedObject var workspace: WorkspaceStore
    let theme: AppTheme
    @Environment(\.dismiss) private var dismiss
    @StateObject private var review = ReviewStore()

    var body: some View {
        NavigationView {
            VStack(spacing: 0) {
                Picker("审阅范围", selection: Binding(get: { review.tab }, set: { review.changeTab($0, workspace: workspace) })) {
                    ForEach(ReviewStore.Tab.allCases, id: \.self) { tab in Text(tab.rawValue).tag(tab) }
                }
                .pickerStyle(.segmented).padding(.horizontal).padding(.vertical, 10)
                .disabled(review.writing)
                List {
                    if let notice = review.notice {
                        Text(verbatim: notice).font(.footnote).textSelection(.enabled)
                    }
                    if let error = review.error {
                        Section {
                            Label(error, systemImage: "exclamationmark.circle").foregroundColor(theme.dangerRed)
                            Button("重新读取") { review.reload(workspace, refresh: true) }
                        }
                    }
                    if review.busy { ProgressView("正在核对电脑…") }
                    if let client = review.client {
                        switch review.tab {
                        case .diff: changes
                        case .files: files
                        case .git, .worktrees:
                            if review.tab == .git { folderPicker }
                            if let repo = review.repository { git(repo, client: client) }
                        }
                    }
                }
                .listStyle(.insetGrouped)
                .id(review.tab)
            }
            .background(theme.groupedBackground)
            .navigationTitle("代码审阅").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") { dismiss() }.disabled(review.writing).accessibilityIdentifier("review.done")
                }
                ToolbarItem(placement: .primaryAction) {
                    Button { review.reload(workspace, refresh: true) } label: { Image(systemName: "arrow.clockwise") }
                        .accessibilityLabel("刷新审阅").disabled(review.busy || review.writing)
                }
            }
        }
        .navigationViewStyle(.stack)
        .tint(theme.accent)
        .interactiveDismissDisabled(review.writing)
        .onAppear { review.open(workspace) }
        .onChange(of: workspace.reviewTarget) { _ in review.open(workspace) }
        .onChange(of: workspace.access?.canReadFiles) { _ in review.open(workspace) }
        .onDisappear { review.stop() }
        .task { await review.followDesktop() }
        .sheet(item: $review.detail) { detail in
            if let client = review.client {
                ReviewDetailView(workspace: workspace, review: review, client: client, detail: detail, theme: theme)
            }
        }
    }

    @ViewBuilder private var changes: some View {
        if let turn = review.selected {
            Section {
                Menu {
                    Button("整个会话") { review.choose(nil, workspace: workspace) }
                    ForEach(review.turns) { entry in
                        Button {
                            review.choose(entry, workspace: workspace)
                        } label: {
                            Text("第 \(entry.number) 轮" + (entry.available ? "" : " · 检查点不可用"))
                            Text(entry.endedAt ?? entry.id.rawValue)
                        }
                    }
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(review.full ? "整个会话" : "第 \(turn.number) 轮").font(.headline)
                            Text(review.full ? "截至第 \(turn.number) 轮" : "运行 · " + turn.id.rawValue)
                                .font(.caption).foregroundColor(theme.textSecondary).lineLimit(2)
                        }
                        Spacer()
                        Image(systemName: "chevron.up.chevron.down").font(.footnote)
                    }
                }.accessibilityIdentifier("review.range")
            }
        } else if !review.busy && review.error == nil {
            Label("暂无已结束任务的检查点", systemImage: "clock")
        }
        if let patch = review.patch {
            Section {
                if patch.truncated {
                    Label("补丁已截断，统计仅涵盖已收到的行。", systemImage: "exclamationmark.triangle")
                        .foregroundColor(theme.warningAmber).font(.footnote)
                }
                if patch.files.isEmpty && !patch.truncated { Text("此范围没有文件变化").foregroundColor(.secondary) }
                ForEach(patch.files) { file in
                    Button { review.detail = .patch(file) } label: {
                        ChangeRow(path: file.path, note: file.repository, added: file.insertions,
                                  deleted: file.deletions, theme: theme)
                    }.accessibilityIdentifier("review.patch.\(file.id)")
                }
            } header: {
                HStack {
                    Text("变更文件 · \(patch.files.count)")
                    Spacer()
                    ChangeCounts(added: patch.insertions, deleted: patch.deletions, theme: theme)
                }
            }
        }
    }

    @ViewBuilder private var folderPicker: some View {
        if let current = review.location {
            Section {
                Menu {
                    ForEach(review.locations) { location in
                        Button { review.select(location, workspace: workspace) } label: {
                            Text(verbatim: location.name)
                            Text(verbatim: location.cwd)
                        }
                    }
                } label: {
                    HStack {
                        Image(systemName: "folder")
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: current.name).font(.headline).foregroundColor(theme.textPrimary)
                            Text(verbatim: current.cwd).font(.caption).foregroundColor(theme.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer()
                        if review.locations.count > 1 { Image(systemName: "chevron.up.chevron.down").font(.footnote) }
                    }
                }
                .disabled(review.locations.count < 2).accessibilityIdentifier("review.repository")
            }
        }
    }

    @ViewBuilder private var files: some View {
        folderPicker
        if let path = review.path {
            Button { review.browse(review.up, workspace: workspace) } label: {
                Label(path, systemImage: "arrow.up.circle")
            }.accessibilityLabel("上一级目录，当前 \(path)")
        }
        if let directory = review.directory, let folder = review.location {
            Section {
                if directory.truncated { Label("目录已截断，仅显示部分条目", systemImage: "exclamationmark.triangle") }
                if directory.entries.isEmpty && !directory.truncated { Text("空目录").foregroundColor(.secondary) }
                ForEach(directory.entries) { item in
                    Button {
                        if item.kind == .directory { review.browse(item.path, workspace: workspace) }
                        else { review.detail = .file(folder, item.path) }
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: item.kind == .directory ? "folder.fill" : "doc.text")
                                .foregroundColor(item.kind == .directory ? theme.accent : theme.textSecondary)
                            Text(verbatim: item.name).foregroundColor(item.ignored == true ? theme.textSecondary : theme.textPrimary)
                            Spacer()
                            Image(systemName: "chevron.right").font(.caption).foregroundColor(theme.textTertiary)
                        }.frame(minHeight: 28)
                    }.accessibilityIdentifier("review.entry." + item.path)
                }
            }
        }
    }

    private var writable: Bool {
        workspace.access?.canWriteGit == true && workspace.canCreateThread && workspace.thread?.isExecuting != true &&
            workspace.thread?.waitingForInput != true && !review.writing && !review.busy
    }

    @ViewBuilder private func git(_ repo: ReviewRepository, client: ReviewSession) -> some View {
        if !repo.status.isRepo {
            Label("当前目录没有 Git 仓库", systemImage: "folder")
        } else {
            Section {
                Label(repo.status.refName ?? "分离的 HEAD", systemImage: "arrow.triangle.branch").font(.headline)
                if review.tab == .worktrees {
                    Text(verbatim: client.target.cwd).font(.footnote).textSelection(.enabled)
                    if client.target.worktreePath != nil {
                        Text("来源仓库 · " + client.target.projectRoot).font(.footnote).foregroundColor(.secondary)
                        if let origin = review.sourceBranch { Text("创建来源 · " + origin).font(.footnote) }
                    }
                }
                if let head = repo.status.headSha {
                    HStack {
                        Text(verbatim: String(head.prefix(10))).font(.system(.footnote, design: .monospaced))
                        Spacer()
                        if repo.status.hasUpstream { Text("↑ \(repo.status.aheadCount)  ↓ \(repo.status.behindCount)") }
                        Text(repo.status.dirty ? "有未提交修改" : "工作区干净")
                    }.font(.footnote).foregroundColor(theme.textSecondary)
                }
                if workspace.access?.canWriteGit != true {
                    Label("Git 只读。重新配对时选择“操作与 Git”可申请写入。", systemImage: "lock").font(.footnote)
                } else if !repo.verified {
                    Text("无法确认仓库根目录、提交或分支，暂时只读。").font(.footnote)
                } else if workspace.thread?.isExecuting == true || workspace.thread?.waitingForInput == true {
                    Text("会话正在执行或等待输入，结束后可操作。").font(.footnote)
                } else if repo.location.primary, (repo.branchMismatch || client.target.branch == nil), let ref = repo.current {
                    Text("电脑分支已变更。会话仍记录为 \(client.target.branch ?? "未知")。").font(.footnote)
                    Button("同步会话分支") { review.propose(.bind(ref)) }.disabled(!writable)
                }
            } header: { Text(review.tab == .git ? "当前分支" : "会话绑定") }
            if review.tab == .git { gitChanges(repo) }
            else { worktrees(repo, client: client) }
        }
    }

    @ViewBuilder private func gitChanges(_ repo: ReviewRepository) -> some View {
        let changes = repo.status.workingTree
        if repo.status.dirty {
            Section {
                if changes.filesOmitted == true || (changes.fileCount ?? 0) > changes.files.count {
                    Text("电脑只返回了部分文件").font(.footnote)
                }
                ForEach(changes.files) { change in
                    Button { review.detail = .working(repo, change) } label: {
                        ChangeRow(path: change.path, note: nil, added: change.insertions, deleted: change.deletions, theme: theme)
                    }.accessibilityIdentifier("review.change." + change.path)
                }
            } header: {
                HStack {
                    Text("工作区变更 · \(changes.fileCount ?? changes.files.count)")
                    Spacer()
                    ChangeCounts(added: changes.insertions, deleted: changes.deletions, theme: theme)
                }
            }
        }
        Section {
            if repo.status.dirty { Text("先在电脑处理未提交修改，再切换分支。").font(.footnote).foregroundColor(.secondary) }
            ForEach(repo.refs) { ref in
                Button { review.propose(.checkout(ref)) } label: {
                    HStack {
                        Image(systemName: ref.isRemote == true ? "cloud" : "arrow.triangle.branch")
                        Text(verbatim: ref.name).foregroundColor(theme.textPrimary)
                        Spacer()
                        if ref.current { Image(systemName: "checkmark") }
                        else if ref.worktreePath != nil { Text("工作树").font(.caption) }
                    }
                }
                .disabled(!writable || !repo.verified || ref.current || repo.status.dirty || repo.branchMismatch || ref.worktreePath != nil)
            }
        } header: { Text("切换分支") }
    }

    @ViewBuilder private func worktrees(_ repo: ReviewRepository, client: ReviewSession) -> some View {
        Section {
            ForEach(repo.checkouts) { ref in
                Button { review.propose(.bind(ref)) } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: ref.name).foregroundColor(theme.textPrimary)
                            Text(verbatim: ref.worktreePath ?? "").font(.caption).foregroundColor(theme.textSecondary)
                            if let origin = review.createdFrom(ref) {
                                Text("本机创建时来源 · " + origin).font(.caption).foregroundColor(theme.textSecondary)
                            }
                        }
                        Spacer()
                        if ref.current { Image(systemName: "checkmark") }
                        else { Image(systemName: "chevron.right").font(.footnote) }
                    }
                }
                .accessibilityIdentifier("review.worktree." + ref.name)
                .disabled(!writable || !repo.verified || ref.current)
            }
        } header: { Text("切换工作树") }
        if workspace.access?.canWriteGit == true {
            Section {
                if client.target.worktreePath != nil {
                    Text("创建新工作树前，请先切回项目目录。")
                    Text(verbatim: client.target.projectRoot).font(.footnote).foregroundColor(.secondary)
                } else {
                    Menu {
                        ForEach(repo.refs) { ref in Button(ref.name) { review.base = ref } }
                    } label: {
                        HStack {
                            Text("来源分支").foregroundColor(theme.textPrimary)
                            Spacer()
                            Text(verbatim: review.base?.name ?? "选择分支")
                            Image(systemName: "chevron.up.chevron.down").font(.footnote)
                        }
                    }
                    TextField("新分支名", text: $review.branch)
                        .textInputAutocapitalization(.never).disableAutocorrection(true)
                        .accessibilityIdentifier("review.branch")
                    Button("核对创建信息") {
                        if let base = review.base { review.propose(.create(base: base, name: review.branch)) }
                    }
                    .disabled(!writable || !repo.verified || repo.branchMismatch || review.branch.isEmpty || review.base == nil)
                    .accessibilityIdentifier("review.create")
                }
            } header: { Text("新建工作树") } footer: {
                Text("从来源分支的提交创建。未提交修改留在原目录。电脑分配路径后，再确认是否切换会话。")
            }
        }
    }
}

private struct ChangeRow: View {
    let path: String
    let note: String?
    let added: Int
    let deleted: Int
    let theme: AppTheme

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "doc.text").foregroundColor(theme.textSecondary)
            VStack(alignment: .leading, spacing: 3) {
                if let note { Text(verbatim: note).font(.caption).foregroundColor(theme.textSecondary) }
                Text(verbatim: path.isEmpty ? "未完整返回的补丁" : path)
                    .foregroundColor(theme.textPrimary).multilineTextAlignment(.leading)
            }
            Spacer(minLength: 0)
            ChangeCounts(added: added, deleted: deleted, theme: theme)
            Image(systemName: "chevron.right").font(.caption).foregroundColor(theme.textTertiary)
        }.frame(minHeight: 30)
    }
}

struct ChangeCounts: View {
    let added: Int
    let deleted: Int
    let theme: AppTheme
    var body: some View {
        HStack(spacing: 6) {
            Text("+\(added)").foregroundColor(theme.diffAddedText)
            Text("−\(deleted)").foregroundColor(theme.diffRemovedText)
        }.font(.system(.footnote, design: .monospaced)).fixedSize()
    }
}
