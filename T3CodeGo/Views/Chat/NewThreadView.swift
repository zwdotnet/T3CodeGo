import AgentAppCore
import SwiftUI
import T3ClientCore

@MainActor
struct NewThreadView: View {
    @ObservedObject var workspace: WorkspaceStore
    let profile: ConnectionProfile
    let projectID: ProjectID
    let theme: AppTheme
    @Environment(\.dismiss) private var dismiss
    @StateObject private var composer: ComposerStore
    @State private var failed = false

    init(workspace: WorkspaceStore, profile: ConnectionProfile, projectID: ProjectID, theme: AppTheme) {
        self.workspace = workspace
        self.profile = profile
        self.projectID = projectID
        self.theme = theme
        _composer = StateObject(wrappedValue: ComposerStore(storage: workspace.delivery))
    }

    private var project: ProjectSummary? {
        workspace.workspace?.snapshot.projects.first { $0.id == projectID && $0.archivedAt == nil }
    }

    var body: some View {
        NavigationView {
            VStack(spacing: 12) {
                if let project, profile.id == workspace.active?.id {
                    Spacer(minLength: 12)
                    AppMark(size: 52)
                    Text(project.title).font(.title2.weight(.semibold))
                    Text(profile.label + " · " + project.workspaceRoot)
                        .font(.subheadline).foregroundColor(theme.textSecondary).lineLimit(2).truncationMode(.middle)
                        .padding(.horizontal, 24).multilineTextAlignment(.center)
                    Spacer(minLength: 12)
                    if let scope = composer.scope {
                        ConversationComposer(store: composer, workspace: workspace, address: scope, theme: theme,
                                             newProject: project, created: { dismiss() })
                            .id(scope)
                    } else if failed {
                        Text("无法读取新对话草稿。")
                        Button("重试") { Task { await restore() } }
                    } else { ProgressView() }
                } else { Text("当前项目已不可用").foregroundColor(.secondary) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(theme.background.ignoresSafeArea())
            .navigationTitle("新建对话").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }.disabled(composer.committing).accessibilityIdentifier("new.close")
                }
            }
        }
        .navigationViewStyle(.stack)
        .interactiveDismissDisabled(composer.committing)
        .task { await restore() }
        .onChange(of: workspace.livePhase) { if $0 == .synchronized { workspace.loadModels() } }
    }

    private func restore() async {
        failed = false
        workspace.loadModels()
        do {
            let scope = try await workspace.delivery.newThreadScope(profile: profile, project: projectID)
            if !Task.isCancelled { composer.select(scope) }
        } catch { failed = true }
    }
}
