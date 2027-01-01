import AgentAppCore
import SwiftUI
import T3ClientCore

/// 抽屉与双栏共用。用户收起最后一个文件夹后，下一次 shell 更新也要保持全部收起。
@MainActor
final class SidebarState: ObservableObject {
    struct Expansion {
        var folders = Set<ProjectID>()
        var showingAll = Set<ProjectID>()
        var lastThread: ThreadID?
    }

    @Published var expansion: [UUID: Expansion] = [:]
    @Published var archived = false
    @Published var searching = false
    @Published var query = ""
    @Published var attentionExpanded = true

    func reveal(_ workspace: CachedWorkspace, connection: UUID, initial: Bool) {
        let restored = expansion[connection] != nil && expansion[connection]?.lastThread == workspace.threadId
        guard let project = workspace.projectId else { return }
        if let id = workspace.threadId, let thread = workspace.snapshot.thread(id), !thread.isSubagent {
            archived = workspace.snapshot.archivedThreads.contains { $0.id == id }
            if restored { return }
            expansion[connection, default: Expansion()].lastThread = id
            let rows = workspace.snapshot.listedThreads(archived: archived).filter { $0.projectId == project }
            if let index = rows.firstIndex(where: { $0.id == id }), index >= 5 {
                expansion[connection, default: Expansion()].showingAll.insert(project)
            }
        }
        if !initial || !restored { expansion[connection, default: Expansion()].folders.insert(project) }
    }

    func clearSearch() {
        searching = false
        query = ""
    }
}

@MainActor
struct WorkspaceSidebar: View {
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @ObservedObject var store: WorkspaceStore
    @ObservedObject var state: SidebarState
    let theme: AppTheme
    let add: () -> Void
    let pairAgain: () -> Void
    let remove: () -> Void
    let open: (ThreadListing) -> Void
    let create: (ProjectID) -> Void
    let settings: () -> Void
    let toggleTheme: () -> Void
    let previewEnabled: Bool
    let preview: (PreviewConversation) -> Void

    private var query: String { state.query.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        let threads = store.workspace?.snapshot.listedThreads(archived: state.archived) ?? []
        VStack(spacing: 0) {
            if let workspace = store.workspace, !state.archived, !state.searching {
                attention(threads.filter { workspace.attention(for: $0) != nil }, projects: workspace.snapshot.projects)
            }
            navigation
            if state.searching { searchField }
            if let host = store.active {
                connection(host)
            } else {
                Button(action: add) {
                    Label("添加电脑", systemImage: "plus.circle")
                        .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                }
                .padding(.horizontal, 16).accessibilityIdentifier("sidebar.pair")
            }
            Divider()
            ScrollView(.vertical, showsIndicators: false) {
                LazyVStack(alignment: .leading, spacing: 3) {
                    if let host = store.active, let workspace = store.workspace {
                        projects(workspace, threads: threads, connection: host.id)
                    } else if store.loading {
                        ProgressView("读取项目…").padding(12)
                    }
                    if let issue = store.issue {
                        Text(issue.localizedDescription).font(.footnote).foregroundColor(theme.dangerRed).padding(10)
                    }
                    if !store.directory.retired.isEmpty {
                        Button("有旧授权待清理，点此重试") { Task { await store.restore() } }
                            .font(.footnote).foregroundColor(theme.warningAmber).padding(10)
                    }
                    if previewEnabled {
                        ForEach(PreviewConversation.allCases, id: \.self) { conversation in
                            Button { preview(conversation) } label: {
                                Label(conversation == .standard ? "聊天预览" : "长对话预览", systemImage: "bubble.left")
                                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            }
                            .accessibilityIdentifier("sidebar.\(conversation.rawValue)")
                        }
                    }
                }
                .padding(.horizontal, 10).padding(.vertical, 8)
            }
            Divider()
            footer
        }
        .buttonStyle(.plain)
        .foregroundColor(theme.textPrimary)
        .background(theme.sidebarBackground.ignoresSafeArea())
        .disabled(store.changingConnection)
        .onAppear { reveal(initial: true) }
        .onChange(of: store.workspace?.projectId) { _ in reveal(initial: true) }
        .onChange(of: store.workspace?.threadId) { id in
            if id != nil { reveal(initial: false) }
        }
        .onChange(of: store.active?.id) { _ in
            state.clearSearch()
            state.archived = false
            let valid = Set(store.directory.profiles.map(\.id))
            state.expansion = state.expansion.filter { valid.contains($0.key) }
        }
    }

    private func reveal(initial: Bool) {
        guard let host = store.active, let workspace = store.workspace else { return }
        state.reveal(workspace, connection: host.id, initial: initial)
    }

    @ViewBuilder
    private func attention(_ threads: [ThreadListing], projects: [ProjectSummary]) -> some View {
        Button {
            Haptic.selection()
            withAnimation(state.attentionExpanded ? MotionCurves.foldClose : MotionCurves.foldOpen) {
                state.attentionExpanded.toggle()
            }
        } label: {
            HStack {
                Text("关注会话").font(.system(size: 14, weight: .medium))
                Spacer()
                if threads.isEmpty {
                    Text("暂无动态").font(.caption).foregroundColor(theme.textTertiary)
                } else {
                    Image(systemName: state.attentionExpanded ? "chevron.down" : "chevron.right").font(.caption)
                }
            }
            .foregroundColor(theme.textSecondary)
            .padding(.horizontal, 18).frame(minHeight: 44).contentShape(Rectangle())
        }
        .disabled(threads.isEmpty)
        .accessibilityLabel("关注会话")
        .accessibilityValue(threads.isEmpty ? "暂无动态" : (state.attentionExpanded ? "已展开" : "已收起"))
        .accessibilityIdentifier("sidebar.attention")
        if state.attentionExpanded && !threads.isEmpty {
            let names = Dictionary(uniqueKeysWithValues: projects.map { ($0.id, $0.title) })
            let count = min(threads.count, verticalSizeClass == .compact ? 1 : 3)
            ScrollView(.vertical, showsIndicators: threads.count > count) {
                LazyVStack(spacing: 0) {
                    ForEach(threads) { thread in
                        row(thread, duplicate: false, attentionProject: names[thread.projectId] ?? "")
                    }
                }.padding(.horizontal, 10)
            }
            .frame(height: CGFloat(count) * 50).padding(.bottom, 6)
        }
        Divider()
    }

    private var navigation: some View {
        HStack(spacing: 0) {
            tab("工作区", archive: false)
            Divider().frame(height: 15).padding(.horizontal, 12)
            tab("已归档", archive: true)
            Spacer(minLength: 2)
            Button {
                if state.searching { state.clearSearch() } else { state.searching = true }
            } label: {
                Image(systemName: state.searching ? "xmark" : "magnifyingglass").frame(width: 44, height: 44)
            }
            .accessibilityLabel("搜索会话").accessibilityIdentifier("sidebar.search")
            Button(action: store.refresh) {
                if store.loading { ProgressView().frame(width: 44, height: 44) }
                else { Image(systemName: "arrow.triangle.2.circlepath").frame(width: 44, height: 44) }
            }
            .disabled(store.active == nil || store.loading)
            .accessibilityLabel("刷新项目").accessibilityIdentifier("workspace.refresh")
        }
        .foregroundColor(theme.textSecondary)
        .padding(.leading, 16).padding(.trailing, 8).padding(.vertical, 4)
    }

    private func tab(_ title: String, archive: Bool) -> some View {
        let selected = archive == state.archived
        return Button(title) { state.archived = archive }
            .font(.system(size: 15, weight: selected ? .semibold : .regular))
            .foregroundColor(selected ? theme.accent : theme.textSecondary)
            .frame(minHeight: 44).accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityIdentifier(archive ? "sidebar.archive" : "sidebar.active")
    }

    private var searchField: some View {
        HStack {
            Image(systemName: "magnifyingglass").foregroundColor(theme.textTertiary)
            TextField("搜索项目或会话", text: $state.query)
                .textInputAutocapitalization(.never).disableAutocorrection(true)
                .accessibilityIdentifier("sidebar.query")
        }
        .font(.subheadline).padding(10)
        .background(RoundedRectangle(cornerRadius: 12).fill(theme.surfaceElevated))
        .padding(.horizontal, 14).padding(.bottom, 6)
    }

    private func connection(_ host: ConnectionProfile) -> some View {
        Menu {
            ForEach(store.directory.profiles) { item in
                Button { Task { await store.select(item.id) } } label: {
                    Label(item.label + " · " + item.baseURL.absoluteString,
                          systemImage: item.id == host.id ? "checkmark" : "desktopcomputer")
                }
            }
            Divider()
            Button(action: add) { Label("添加电脑", systemImage: "plus") }
            Button(action: pairAgain) { Label("重新配对", systemImage: "qrcode") }
            Button(role: .destructive, action: remove) { Label("移除这台电脑", systemImage: "trash") }
        } label: {
            HStack(spacing: 9) {
                Image(systemName: "server.rack")
                Text(host.label).font(.headline).lineLimit(1)
                Spacer(minLength: 4)
                Circle().fill(store.livePhase == .synchronized && !store.offline ? theme.onlineGreen : theme.warningAmber)
                    .frame(width: 7, height: 7)
                Text(connectionStatus).font(.caption).foregroundColor(theme.textSecondary).lineLimit(1)
                Image(systemName: "chevron.down").font(.caption2).foregroundColor(theme.textSecondary)
            }
            .frame(minHeight: 50).contentShape(Rectangle())
        }
        .padding(.horizontal, 17).accessibilityIdentifier("connections.menu")
    }

    private var connectionStatus: String {
        if store.offline { return "离线" }
        if store.livePhase == .reconnecting { return "重连中" }
        if let access = store.access, !access.canOperate { return "只读" }
        if store.livePhase == .synchronized { return "已同步" }
        return store.issue == nil ? "连接中" : "连接异常"
    }

    @ViewBuilder
    private func projects(_ workspace: CachedWorkspace, threads: [ThreadListing], connection: UUID) -> some View {
        let snapshot = workspace.snapshot
        let rows = Dictionary(grouping: threads, by: \.projectId)
        let duplicates = Dictionary(grouping: snapshot.projects, by: \.title)
        let visible = snapshot.projectsByActivity(in: threads).filter { project in
            let items = rows[project.id] ?? []
            if state.archived && items.isEmpty && project.archivedAt == nil { return false }
            if !state.archived && project.archivedAt != nil && items.isEmpty { return false }
            return matches(project) || items.contains { $0.title.localizedCaseInsensitiveContains(query) }
        }
        if visible.isEmpty {
            Text(!query.isEmpty ? "没有匹配的会话" : (state.archived ? "暂无归档" : "这台电脑还没有项目"))
                .font(.subheadline).foregroundColor(theme.textSecondary).padding(12)
        }
        ForEach(visible) { project in
            let items = rows[project.id] ?? []
            let matching = matches(project) ? items : items.filter { $0.title.localizedCaseInsensitiveContains(query) }
            projectSection(project, rows: matching, connection: connection,
                           duplicate: (duplicates[project.title]?.count ?? 0) > 1)
        }
    }

    private func matches(_ project: ProjectSummary) -> Bool {
        query.isEmpty || project.title.localizedCaseInsensitiveContains(query) ||
            project.workspaceRoot.localizedCaseInsensitiveContains(query)
    }

    @ViewBuilder
    private func projectSection(_ project: ProjectSummary, rows: [ThreadListing], connection: UUID,
                                duplicate: Bool) -> some View {
        let expansion = state.expansion[connection] ?? SidebarState.Expansion()
        let expanded = !query.isEmpty || expansion.folders.contains(project.id)
        let all = !query.isEmpty || expansion.showingAll.contains(project.id)
        HStack(spacing: 6) {
            Button {
                Haptic.selection()
                withAnimation(expanded ? MotionCurves.foldClose : MotionCurves.foldOpen) {
                    if expanded { _ = state.expansion[connection, default: .init()].folders.remove(project.id) }
                    else { _ = state.expansion[connection, default: .init()].folders.insert(project.id) }
                }
            } label: {
                HStack(spacing: 9) {
                    Image(systemName: expanded ? "folder.fill" : "folder").foregroundColor(theme.textSecondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(project.title).font(.system(size: 14, weight: .medium)).lineLimit(1)
                        if duplicate {
                            Text(project.workspaceRoot).lineLimit(1).truncationMode(.middle)
                                .font(.caption2).foregroundColor(theme.textSecondary)
                        }
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
            }
            .disabled(!query.isEmpty)
            .accessibilityValue(expanded ? "已展开" : "已收起")
            .accessibilityIdentifier("project." + project.id.rawValue)
            if !state.archived, project.archivedAt == nil, store.canCreateThread {
                Button { create(project.id) } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "plus.circle")
                        if expanded { Text("对话").font(.caption) }
                    }
                    .foregroundColor(theme.textSecondary).frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                }
                .accessibilityLabel("新建对话").accessibilityIdentifier("project.new." + project.id.rawValue)
            }
        }
        .padding(.horizontal, 8)
        if expanded {
            let titles = Dictionary(grouping: rows, by: \.title)
            ForEach(Array(rows.prefix(all ? rows.count : 5))) { thread in
                row(thread, duplicate: (titles[thread.title]?.count ?? 0) > 1)
            }
            if rows.count > 5 && query.isEmpty {
                Button {
                    withAnimation(all ? MotionCurves.foldClose : MotionCurves.foldOpen) {
                        if all { _ = state.expansion[connection, default: .init()].showingAll.remove(project.id) }
                        else { _ = state.expansion[connection, default: .init()].showingAll.insert(project.id) }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Text(all ? "收起" : "展开其余 \(rows.count - 5) 条")
                        Image(systemName: all ? "chevron.up" : "chevron.down")
                    }
                    .font(.caption).foregroundColor(theme.textTertiary).frame(maxWidth: .infinity, minHeight: 36)
                }
            }
        }
    }

    private func row(_ thread: ThreadListing, duplicate: Bool, attentionProject: String? = nil) -> some View {
        let selected = thread.id == store.thread?.id
        return Button { open(thread) } label: {
            HStack(spacing: 8) {
                if attentionProject != nil && !thread.isExecuting {
                    Circle().fill(theme.onlineGreen).frame(width: 8, height: 8).frame(width: 14)
                        .accessibilityLabel("已完成，未读")
                } else { status(thread).frame(width: 14) }
                VStack(alignment: .leading, spacing: 2) {
                    Text(thread.title.isEmpty ? "未命名会话" : thread.title).lineLimit(1)
                        .font(.system(size: 14, weight: selected ? .medium : .regular))
                    if let attentionProject {
                        Text(attentionProject).lineLimit(1).font(.caption2).foregroundColor(theme.textSecondary)
                    } else if duplicate {
                        Text(thread.id.rawValue).lineLimit(1).truncationMode(.middle).font(.caption2)
                    }
                }
                Spacer(minLength: 0)
                if let date = thread.updatedDate {
                    let session = SessionSummary(id: thread.id.rawValue, lastActive: date.timeIntervalSince1970)
                    Text(session.relativeTimeString)
                        .font(.system(size: 11.5)).monospacedDigit()
                        .foregroundColor(theme.textTertiary).fixedSize()
                }
            }
            .padding(.horizontal, 9).frame(maxWidth: .infinity, minHeight: attentionProject == nil ? 38 : 50, alignment: .leading)
            .foregroundColor(selected || attentionProject != nil ? theme.textPrimary : theme.textSecondary)
            .background(RoundedRectangle(cornerRadius: 10).fill(selected ? theme.selectedRow : Color.clear))
            .contentShape(Rectangle())
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier((attentionProject == nil ? "thread." : "attention.thread.") + thread.id.rawValue)
    }

    @ViewBuilder
    private func status(_ thread: ThreadListing) -> some View {
        if thread.waitingForInput {
            Image(systemName: "questionmark.circle").foregroundColor(theme.warningAmber).accessibilityLabel("等待输入")
        } else if thread.isExecuting {
            ProgressView().scaleEffect(0.62).frame(width: 14, height: 14).accessibilityLabel("运行中")
        } else if thread.status == "queued" {
            Image(systemName: "clock").foregroundColor(theme.textSecondary).accessibilityLabel("排队中")
        } else { Color.clear.frame(width: 14, height: 14) }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            AppMark(size: 28)
            Text("T3CodeGo").font(.headline)
            Spacer()
            Button(action: toggleTheme) {
                Image(systemName: theme.isDark ? "moon.fill" : "sun.max.fill").frame(width: 36, height: 36)
                    .background(Circle().fill(theme.surfaceElevated))
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("切换主题").accessibilityIdentifier("sidebar.theme")
            Button(action: settings) {
                Image(systemName: "gearshape").frame(width: 36, height: 36)
                    .background(Circle().fill(theme.surfaceElevated))
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("设置").accessibilityIdentifier("sidebar.settings")
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
    }
}
