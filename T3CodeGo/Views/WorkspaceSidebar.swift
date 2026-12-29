import AgentAppCore
import SwiftUI
import T3ClientCore

@MainActor
struct WorkspaceSidebar: View {
    @ObservedObject var store: WorkspaceStore
    let theme: AppTheme
    let add: () -> Void
    let pairAgain: () -> Void
    let remove: () -> Void
    let open: (ThreadListing) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let active = store.active {
                HStack(alignment: .center) {
                    Menu {
                        ForEach(store.directory.profiles) { host in
                            Button {
                                Task { await store.select(host.id) }
                            } label: {
                                Label(host.label + " · " + host.baseURL.absoluteString,
                                      systemImage: host.id == active.id ? "checkmark" : "desktopcomputer")
                            }
                        }
                        Divider()
                        Button(action: add) { Label("添加电脑", systemImage: "plus") }
                        Button(action: pairAgain) { Label("重新配对", systemImage: "qrcode") }
                        Button(role: .destructive, action: remove) { Label("移除这台电脑", systemImage: "trash") }
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text(active.label).font(.headline).lineLimit(1)
                                Image(systemName: "chevron.down").font(.caption)
                            }
                            Text(active.baseURL.absoluteString).font(.caption).lineLimit(1).truncationMode(.middle)
                        }
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    }
                    .accessibilityIdentifier("connections.menu")
                    Button(action: store.refresh) {
                        Image(systemName: "arrow.clockwise").frame(width: 44, height: 44)
                    }
                    .disabled(store.loading)
                    .accessibilityLabel("刷新项目")
                }
                .padding(.horizontal, 10)
                Text(connectionDescription)
                    .font(.caption)
                    .foregroundColor(theme.textSecondary)
                    .padding(.horizontal, 10)
                    .accessibilityIdentifier("connections.access")
                Divider()
                if let workspace = store.workspace {
                    if workspace.snapshot.projects.isEmpty {
                        Text("这台电脑还没有项目").font(.subheadline).foregroundColor(theme.textSecondary)
                    }
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(workspace.snapshot.projects) { project in
                            let selected = project.id == workspace.projectId
                            Button { store.chooseProject(project.id) } label: {
                                projectLabel(project, selected: selected)
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("project." + project.id.rawValue)
                            if selected {
                                ProjectThreads(snapshot: workspace.snapshot, project: project.id,
                                               selected: workspace.threadId, theme: theme, open: open)
                                    .id(project.id)
                            }
                        }
                    }
                } else if store.loading {
                    ProgressView("读取项目…").padding(.horizontal, 10)
                }
                if let issue = store.issue {
                    Text(issue.localizedDescription).font(.footnote).foregroundColor(.red).padding(.horizontal, 10)
                }
            } else {
                Button(action: add) { Label("添加电脑", systemImage: "plus.circle").frame(minHeight: 44) }
                    .padding(.horizontal, 12).accessibilityIdentifier("sidebar.pair")
            }
            if !store.directory.retired.isEmpty {
                Button("有旧授权待清理，点此重试") { Task { await store.restore() } }
                    .font(.footnote).foregroundColor(.orange)
            }
        }
        .disabled(store.changingConnection)
    }

    private var connectionDescription: String {
        if store.livePhase == .reconnecting { return "连接中断 · 正在重连" }
        if store.offline { return "离线 · 仅显示本机缓存" }
        guard let access = store.access else { return store.loading ? "正在连接…" : "未验证会话" }
        let authorization = (access.canOperate ? "已授予读取和操作" : "只读授权") + " · " + access.kind.rawValue
        switch store.livePhase {
        case .synchronized: return authorization + " · 已同步"
        case .connecting: return authorization + " · 同步中"
        default: return authorization
        }
    }

    private func projectLabel(_ project: ProjectSummary, selected: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: project.archivedAt != nil ? "archivebox" : (selected ? "folder.fill" : "folder"))
                .foregroundColor(selected ? theme.accent : theme.textSecondary)
            VStack(alignment: .leading, spacing: 3) {
                Text(project.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                Text(project.workspaceRoot).font(.caption2).foregroundColor(theme.textSecondary)
                    .lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 0)
            Image(systemName: selected ? "chevron.down" : "chevron.right").font(.caption2)
        }
        .padding(10).contentShape(Rectangle())
    }
}

private struct ProjectThreads: View {
    let active: [ThreadListing]
    let archived: [ThreadListing]
    let selected: ThreadID?
    let theme: AppTheme
    let open: (ThreadListing) -> Void
    private let duplicateTitles: Set<String>
    @State private var showArchive: Bool

    init(snapshot: ShellSnapshot, project: ProjectID, selected: ThreadID?, theme: AppTheme,
         open: @escaping (ThreadListing) -> Void) {
        let active = snapshot.threads.filter { $0.projectId == project }
        let archived = snapshot.archivedThreads.filter { $0.projectId == project }
        self.active = active
        self.archived = archived
        self.selected = selected
        self.theme = theme
        self.open = open
        duplicateTitles = Set(Dictionary(grouping: active + archived, by: \.title).compactMap { key, group in
            group.count > 1 ? key : nil
        })
        _showArchive = State(initialValue: archived.contains { $0.id == selected })
    }

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 3) {
            if active.isEmpty && archived.isEmpty {
                Text("暂无会话").font(.footnote).foregroundColor(theme.textSecondary).padding(10)
            }
            ForEach(active) { row($0) }
            if !archived.isEmpty {
                Button { showArchive.toggle() } label: {
                    Label("已归档（\(archived.count)）", systemImage: showArchive ? "chevron.down" : "chevron.right")
                        .font(.footnote).frame(minHeight: 44)
                }
                .padding(.horizontal, 10)
                .accessibilityIdentifier("project.archive")
                if showArchive { ForEach(archived) { row($0) } }
            }
        }
        .padding(.leading, 16)
        .onChange(of: archived.contains { $0.id == selected }) { isArchived in
            if isArchived { showArchive = true }
        }
    }

    private func row(_ thread: ThreadListing) -> some View {
        Button { open(thread) } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    if thread.pendingRuntimeRequest != nil || thread.status == "waiting" {
                        Image(systemName: "questionmark.circle").foregroundColor(.orange).accessibilityLabel("等待输入")
                    } else if thread.status == "queued" {
                        Image(systemName: "clock").foregroundColor(theme.textSecondary).accessibilityLabel("排队中")
                    } else if ["preparing", "starting", "running"].contains(thread.status) {
                        Image(systemName: "circle.fill").font(.system(size: 8)).foregroundColor(.green).accessibilityLabel("运行中")
                    }
                    Text(thread.title.isEmpty ? "未命名线程" : thread.title).lineLimit(2)
                }
                if duplicateTitles.contains(thread.title) {
                    Text(thread.id.rawValue).font(.caption2).lineLimit(1).truncationMode(.middle)
                        .foregroundColor(theme.textSecondary)
                }
            }
            .font(.subheadline)
            .padding(.horizontal, 10).padding(.vertical, 6)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .background(thread.id == selected ? theme.selectedRow : Color.clear)
            .cornerRadius(10).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("thread." + thread.id.rawValue)
    }
}
