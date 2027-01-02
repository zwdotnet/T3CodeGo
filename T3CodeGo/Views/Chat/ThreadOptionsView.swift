import AgentAppCore
import SwiftUI
import T3ClientCore

struct NewThreadOptions {
    var model: ThreadListing.Model?
    var runtime = RuntimeMode.approvalRequired
    var interaction = InteractionMode.standard
}

extension RuntimeMode {
    var title: String {
        switch self {
        case .approvalRequired: return "需要审批"
        case .autoAcceptEdits: return "自动接受编辑"
        case .auto: return "自动"
        case .fullAccess: return "完全访问"
        }
    }
}

@MainActor
struct ThreadOptionsView: View {
    enum Page: String, Identifiable {
        case models, execution
        var id: String { rawValue }
    }
    let page: Page
    @ObservedObject var workspace: WorkspaceStore
    let scope: DeliveryScope
    let project: ProjectSummary?
    @Binding var options: NewThreadOptions
    @Environment(\.dismiss) private var dismiss
    @State private var updating = false
    @State private var issue: T3Error?
    @State private var query = ""

    private var cwd: String { project?.workspaceRoot ?? workspace.thread?.worktreePath ?? workspace.project?.workspaceRoot ?? "" }
    private var selection: ThreadListing.Model? {
        if let project { return options.model ?? workspace.catalog?.defaultSelection(in: project) }
        return workspace.thread?.modelSelection
    }
    private var provider: ModelCatalog.Provider? { workspace.catalog?.provider(for: selection) }
    private var runtime: String? { project == nil ? workspace.thread?.runtimeMode : options.runtime.rawValue }
    private var interaction: String? { project == nil ? workspace.thread?.interactionMode : options.interaction.rawValue }
    private var writable: Bool {
        guard workspace.canCreateThread, workspace.active?.id == scope.connectionId else { return false }
        if project != nil { return true }
        return workspace.thread?.isSubagent == false && workspace.composer.scope == scope &&
            workspace.composer.availability != .archived
    }

    var body: some View {
        NavigationView {
            Form {
                if let error = issue ?? workspace.modelIssue {
                    Label(error.localizedDescription, systemImage: "exclamationmark.circle").foregroundColor(.orange)
                }
                if workspace.loadingModels || updating {
                    ProgressView(updating ? "等待电脑确认…" : "正在读取模型…")
                }
                if page == .models { modelList } else { execution }
            }
            .disabled(updating)
            .navigationTitle(page == .models ? "模型与推理" : "权限与模式")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { workspace.loadModels(refresh: true) } label: { Image(systemName: "arrow.clockwise") }
                        .disabled(workspace.loadingModels || updating || workspace.livePhase != .synchronized)
                        .accessibilityLabel("刷新模型列表")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }.accessibilityIdentifier("options.done")
                }
            }
        }
        .navigationViewStyle(.stack)
        .onAppear { workspace.loadModels() }
        .onChange(of: workspace.livePhase) { if $0 == .synchronized { workspace.loadModels() } }
    }

    @ViewBuilder
    private var modelList: some View {
        Section(header: Text(project == nil ? "当前会话" : "新对话")) {
            if let selection {
                HStack {
                    Text(provider?.label ?? selection.instanceId ?? "模型").foregroundColor(.secondary)
                    Spacer()
                    Text(selection.model).multilineTextAlignment(.trailing)
                }
            }
            if let catalog = workspace.catalog, let selection {
                ForEach(catalog.reasoning(for: selection, in: cwd)) { descriptor in
                    let selected = descriptor.selectedChoice(for: selection)
                    Menu {
                        ForEach(descriptor.options ?? []) { choice in
                            Button { apply(.model(selection.setting(descriptor, to: choice.id))) } label: {
                                if selected?.id == choice.id { Label(choice.label, systemImage: "checkmark") }
                                else { Text(choice.label) }
                            }
                            .accessibilityAddTraits(selected?.id == choice.id ? .isSelected : [])
                        }
                    } label: {
                        HStack {
                            Text("推理强度").foregroundColor(.primary)
                            Spacer()
                            Text(selected?.label ?? "未指定")
                            Image(systemName: "chevron.up.chevron.down").font(.caption)
                        }
                    }
                    .disabled(!writable)
                    .accessibilityValue(selected?.label ?? "未指定")
                    .accessibilityIdentifier("options.reasoning")
                }
            }
            TextField("搜索模型或提供方", text: $query).textInputAutocapitalization(.never).disableAutocorrection(true)
        }
        if let catalog = workspace.catalog {
            if catalog.providers.allSatisfy({ $0.models(in: cwd).isEmpty }) {
                Text("这台电脑没有提供可选模型").foregroundColor(.secondary)
            }
            ForEach(catalog.providers) { provider in
                let models = provider.models(in: cwd).filter { item in
                    query.isEmpty || provider.label.localizedCaseInsensitiveContains(query) ||
                        item.name.localizedCaseInsensitiveContains(query) || item.slug.localizedCaseInsensitiveContains(query)
                }
                if !models.isEmpty {
                    Section(header: Text(provider.label).textCase(nil)) {
                        ForEach(models) { item in
                            let selected = selection?.instanceId == provider.id && selection?.model == item.slug
                            Button {
                                apply(.model(ThreadListing.Model(instanceId: provider.id, model: item.slug)))
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(item.name).foregroundColor(.primary)
                                        if item.slug != item.name { Text(item.slug).font(.caption).foregroundColor(.secondary) }
                                    }
                                    Spacer()
                                    if selected { Image(systemName: "checkmark") }
                                }.contentShape(Rectangle())
                            }
                            .accessibilityAddTraits(selected ? .isSelected : [])
                            .accessibilityIdentifier("options.model." + provider.id + "." + item.slug)
                            .disabled(!writable || selected)
                        }
                    }
                }
            }
        } else if workspace.livePhase != .synchronized {
            Text("连接电脑后可读取模型列表").foregroundColor(.secondary)
        }
    }

    @ViewBuilder
    private var execution: some View {
        Section(header: Text("电脑授权")) {
            HStack {
                Label(workspace.active?.label ?? "电脑", systemImage: "desktopcomputer")
                Spacer()
                Text(workspace.access.map { $0.canOperate ? "可操作" : "只读" } ?? "等待连接").foregroundColor(.secondary)
            }
        }
        Section(header: Text("会话执行权限"), footer: Text("完全访问允许在电脑上直接执行高权限操作。")) {
            let supported = RuntimeMode.allCases.filter { provider?.supportedRuntimeModes?.contains($0.rawValue) ?? true }
            ForEach(supported, id: \.self) { mode in
                option(mode.title, selected: runtime == mode.rawValue) { apply(.runtime(mode)) }
            }
        }
        if provider?.showInteractionModeToggle != false {
            Section(header: Text("交互模式")) {
                option("默认", selected: interaction == InteractionMode.standard.rawValue) { apply(.interaction(.standard)) }
                option("计划", selected: interaction == InteractionMode.plan.rawValue) { apply(.interaction(.plan)) }
            }
        }
    }

    private func option(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(title).foregroundColor(.primary)
                Spacer()
                if selected { Image(systemName: "checkmark") }
            }.contentShape(Rectangle())
        }
        .disabled(!writable || selected).accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func apply(_ setting: ThreadSetting) {
        guard writable, !updating else { return }
        issue = nil
        Haptic.selection()
        if project != nil {
            switch setting {
            case .model(let model):
                options.model = model
                let provider = workspace.catalog?.provider(for: model)
                if provider?.showInteractionModeToggle == false { options.interaction = .standard }
                if let modes = provider?.supportedRuntimeModes, !modes.contains(options.runtime.rawValue) {
                    options.runtime = .approvalRequired
                }
            case .runtime(let mode): options.runtime = mode
            case .interaction(let mode): options.interaction = mode
            }
            return
        }
        updating = true
        Task {
            defer { updating = false }
            do { try await workspace.change(setting, in: scope) }
            catch { issue = error as? T3Error ?? .network }
        }
    }
}
