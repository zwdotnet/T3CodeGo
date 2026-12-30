import AgentAppCore
import SwiftUI
import T3ClientCore

@MainActor
struct WorkspaceHome: View {
    @ObservedObject var store: WorkspaceStore
    let theme: AppTheme
    let split: Bool
    let pair: () -> Void
    let select: () -> Void
    let create: (ProjectID) -> Void
    @State private var selectedProject: ProjectID?

    private var projects: [ProjectSummary] { store.workspace?.snapshot.projects.filter { $0.archivedAt == nil } ?? [] }
    private var project: ProjectSummary? {
        projects.first { $0.id == selectedProject } ?? projects.first { $0.id == store.project?.id } ?? projects.first
    }
    private var reconnect: Bool {
        store.offline || (store.issue != nil && !rePair)
    }
    private var rePair: Bool {
        guard let issue = store.issue else { return false }
        return [.sessionRevoked, .sessionExpired, .sessionChanged, .environmentChanged, .keychain, .readDenied].contains(issue)
    }

    var body: some View {
        VStack(spacing: 12) {
            Spacer(minLength: 12)
            HStack(spacing: 13) {
                AppMark(size: 52)
                Text("T3CodeGo").font(.system(size: 32, weight: .semibold, design: .rounded))
                    .foregroundColor(theme.textPrimary)
            }
            .accessibilityIdentifier("home.brand")
            if !store.restored || store.loading || store.changingConnection {
                ProgressView().padding(.top, 12)
            } else if let host = store.active {
                if rePair {
                    Text(store.issue?.localizedDescription ?? "授权失效").font(.subheadline)
                    Button("重新配对", action: pair).buttonStyle(.borderedProminent).foregroundColor(theme.background)
                } else if reconnect {
                    Text(store.issue?.localizedDescription ?? "这台电脑当前离线").font(.subheadline)
                    Button("重新连接", action: store.refresh).buttonStyle(.borderedProminent).foregroundColor(theme.background)
                } else if projects.isEmpty && store.workspace?.snapshot.projects.isEmpty == true {
                    Text("这台电脑还没有项目").font(.subheadline)
                } else if split {
                    Text("从左侧选择会话").font(.subheadline)
                } else {
                    Button(action: select) { Label("选择会话", systemImage: "sidebar.left") }
                        .frame(minHeight: 44).accessibilityIdentifier("home.select")
                }
                Spacer(minLength: 12)
                targets(host)
            } else if let issue = store.issue {
                Text(issue.localizedDescription).font(.footnote).foregroundColor(theme.dangerRed)
                Button("重试") { Task { await store.restore() } }
            } else {
                Button(action: pair) {
                    Label("连接电脑", systemImage: "desktopcomputer").font(.body.weight(.medium))
                        .padding(.horizontal, 10).frame(minHeight: 30)
                }
                .buttonStyle(.borderedProminent).controlSize(.large).buttonBorderShape(.capsule)
                .foregroundColor(theme.background)
                .padding(.top, 16).accessibilityIdentifier("home.pair")
            }
            if store.active == nil || store.loading || store.changingConnection { Spacer(minLength: 12) }
        }
        .padding(.horizontal, 22).padding(.bottom, 28)
        .foregroundColor(theme.textSecondary).multilineTextAlignment(.center)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: store.active?.id) { _ in selectedProject = nil }
    }

    private func targets(_ host: ConnectionProfile) -> some View {
        VStack(spacing: 10) {
            HStack {
                Menu {
                    ForEach(store.directory.profiles) { item in
                        Button(item.label) { Task { await store.select(item.id) } }
                    }
                } label: { Label(host.label, systemImage: "desktopcomputer") }
                if let project {
                    Divider().frame(height: 16)
                    Menu {
                        ForEach(projects) { item in
                            Button { selectedProject = item.id } label: {
                                Text(item.title)
                                Text(item.workspaceRoot)
                            }
                        }
                    } label: { Label(project.title, systemImage: "folder") }
                }
            }
            .lineLimit(1).font(.subheadline).frame(minHeight: 44)
            if let project, store.canCreateThread {
                Button { create(project.id) } label: {
                    Label("新建对话", systemImage: "square.and.pencil").frame(maxWidth: 360, minHeight: 30)
                }
                .buttonStyle(.borderedProminent).controlSize(.large).buttonBorderShape(.capsule)
                .foregroundColor(theme.background)
                .accessibilityIdentifier("home.new")
            } else if store.access?.canOperate == false {
                Label("当前连接只读", systemImage: "lock").font(.footnote)
            }
        }
    }
}

@MainActor
struct ThreadInfoView: View {
    @ObservedObject var store: WorkspaceStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationView {
            Form {
                if let thread = store.thread {
                    Section(header: Text("会话")) {
                        field("标题", thread.title)
                        field("会话 ID", thread.id.rawValue)
                        if let selection = thread.modelSelection {
                            field("模型", selection.model).accessibilityIdentifier("thread.model")
                            if let provider = selection.instanceId { field("提供方", provider) }
                        }
                        if let window = store.window {
                            field("阅读进度", "已加载 \(window.rows.count) 项" + (window.hasMore ? " · 可继续上翻" : ""))
                                .accessibilityIdentifier("thread.range")
                        }
                    }
                    Section(header: Text("工作区")) {
                        if let host = store.active { field("电脑", host.label) }
                        if let project = store.project {
                            field("项目", project.title)
                            field("目录", thread.worktreePath ?? project.workspaceRoot)
                                .accessibilityIdentifier("thread.workspace")
                        }
                        if let branch = thread.branch { field("分支", branch) }
                    }
                } else { Text("此会话已不可用") }
            }
            .navigationTitle("会话信息").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
        }.navigationViewStyle(.stack)
    }

    private func field(_ name: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(name).font(.footnote).foregroundColor(.secondary)
            Text(verbatim: value).textSelection(.enabled)
        }
    }
}
