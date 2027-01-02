import AgentAppCore
import SwiftUI
import T3ClientCore

@MainActor
struct ConversationComposer: View {
    @ObservedObject var store: ComposerStore
    @ObservedObject var workspace: WorkspaceStore
    let address: DeliveryScope
    let theme: AppTheme
    var info: (() -> Void)?
    var create: ((ProjectID) -> Void)?
    var newProject: ProjectSummary?
    var created: (() -> Void)?
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var transfer = AttachmentTransferStore()
    @StateObject private var voice = DictationStore()
    @State private var options = NewThreadOptions()
    @State private var page: ThreadOptionsView.Page?
    @State private var height: CGFloat = 36
    @State private var composing = false
    @State private var selected: MessageID?

    private var selection: ThreadListing.Model? {
        if let newProject { return options.model ?? workspace.catalog?.defaultSelection(in: newProject) }
        return workspace.thread?.modelSelection
    }
    private var cwd: String { newProject?.workspaceRoot ?? workspace.thread?.worktreePath ?? workspace.project?.workspaceRoot ?? "" }
    private var limited: Bool { workspace.active?.requestedAccess == .readOnly || store.availability == .readOnly || workspace.access?.canOperate == false }
    private var blocked: Bool { composing || voice.recording || voice.waiting || transfer.blocked || store.committing }
    private var running: RunID? { newProject == nil ? store.interruptible : nil }
    private var canSend: Bool {
        if newProject != nil {
            return workspace.canCreateThread && selection?.configured == true && store.draft.hasContent && !blocked
        }
        return store.canSend && !blocked
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            notices
            if let command = store.pendingLaunch, newProject != nil {
                pendingLaunch(command)
            } else if limited || store.availability == .archived {
                Button { page = .execution } label: {
                    Label(limited ? "当前连接只读 · 查看权限" : "已归档 · 查看权限", systemImage: "lock")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
            } else if store.restored {
                commandSuggestions
                VStack(spacing: 0) {
                    AttachmentTray(transfer: transfer, workspace: workspace, scope: address,
                                   files: store.draft.attachments, question: false,
                                   append: { store.attach($0, in: address) },
                                   remove: { store.removeAttachment($0, in: address) })
                        .padding(.horizontal, 12)
                        .disabled(store.committing)
                    editor
                    GeometryReader { geometry in
                        controls(compact: geometry.size.width < 318)
                    }.frame(height: 44)
                }
                .padding(.top, 7).padding(.bottom, 6).padding(.horizontal, 6)
                .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(theme.composerBackground))
                .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).stroke(theme.border, lineWidth: 1))
                if newProject == nil, let usage = workspace.contextUsage {
                    HStack(spacing: 10) {
                        if let tools = usage.toolUses, tools > 0 {
                            HStack(spacing: 4) {
                                Image(systemName: "gauge")
                                    .font(.system(size: 10))
                                Text("\(tools) 步")
                                    .font(.system(size: 10.5))
                                    .monospacedDigit()
                                    .lineLimit(1)
                            }
                        }

                        Spacer(minLength: 4)

                        if usage.usedTokens > 0 {
                            HStack(spacing: 3) {
                                Image(systemName: "cylinder")
                                    .font(.system(size: 9.5))
                                Text("\(SessionUsage.formatTokenCount(Int(clamping: usage.usedTokens))) tok")
                                    .font(.system(size: 10.5))
                                    .monospacedDigit()
                                    .lineLimit(1)
                            }
                        }

                        if let rawPct = usage.percent {
                            let pct = min(100, max(0, rawPct))
                            HStack(spacing: 4) {
                                ZStack {
                                    Circle()
                                        .stroke(theme.textTertiary.opacity(0.3), lineWidth: 1.8)
                                    Circle()
                                        .trim(from: 0, to: CGFloat(pct) / 100.0)
                                        .stroke(pct > 80 ? theme.warningAmber : theme.textSecondary, style: StrokeStyle(lineWidth: 1.8, lineCap: .round))
                                        .rotationEffect(.degrees(-90))
                                }
                                .frame(width: 11, height: 11)
                                Text("\(pct)%")
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .monospacedDigit()
                            }
                        }
                    }
                    .foregroundColor(theme.textTertiary)
                    .padding(.horizontal, 6)
                    .accessibilityIdentifier("composer.context")
                }
            }
        }
        .font(.footnote).foregroundColor(theme.textSecondary)
        .padding(.horizontal, 12).padding(.top, 4).padding(.bottom, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .sheet(item: $page) { page in
            ThreadOptionsView(page: page, workspace: workspace, scope: address, project: newProject, options: $options)
        }
        .onAppear { workspace.loadModels() }
        .onChange(of: store.draft.text.hasPrefix("/")) { if $0 { workspace.loadModels() } }
        .onChange(of: workspace.livePhase) { phase in
            if phase == .synchronized { workspace.loadModels() }
        }
        .onChange(of: limited) { readOnly in
            if readOnly {
                voice.stop()
                transfer.reset()
            }
        }
        .onChange(of: scenePhase) { if $0 == .background { voice.stop() } }
        .onDisappear { voice.stop() }
    }

    @ViewBuilder
    private var notices: some View {
        if store.storageIssue {
            HStack {
                Text("草稿或待核对消息保存失败，请检查可用空间。")
                Spacer()
                Button("重试", action: store.retryStorage)
            }.foregroundColor(theme.dangerRed)
        }
        if let issue = store.issue, issue != .storage {
            Text(issue.localizedDescription).foregroundColor(theme.warningAmber)
        }
        if let message = voice.error {
            HStack {
                Text(message)
                Spacer()
                Button { voice.error = nil } label: { Image(systemName: "xmark.circle") }.accessibilityLabel("关闭语音提示")
            }
        }
        if let pending = store.pending.first(where: { $0.messageId == selected }) ?? store.pending.last {
            pendingRow(pending)
                .padding(.horizontal, 10).padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: 14).fill(theme.warningAmber.opacity(0.09)))
        }
        if let newProject, selection == nil, !workspace.loadingModels, store.pendingLaunch == nil {
            Button { page = .models } label: {
                Label("为「\(newProject.title)」选择模型", systemImage: "cpu").frame(minHeight: 34)
            }.foregroundColor(theme.accent)
        }
    }

    private var placeholder: String {
        if newProject != nil { return "输入第一条消息" }
        switch store.availability {
        case .syncing: return "同步中，可编辑草稿"
        case .offline: return "离线草稿"
        case .busy: return "编辑下一条消息"
        default: return "发消息或创建任务，/ 调用指令"
        }
    }

    private var editor: some View {
        ZStack(alignment: .leading) {
            if store.draft.text.isEmpty && !composing {
                Text(voice.recording ? "正在听写…" : placeholder).font(theme.font(16))
                    .foregroundColor(theme.textTertiary).lineLimit(1).allowsHitTesting(false)
            }
            MessageEditor(text: Binding(get: { store.draft.text }, set: { store.edit($0, in: address) }),
                          height: $height, composing: $composing, theme: theme)
                .frame(height: height).clipped().disabled(voice.recording || voice.waiting || store.committing)
                .accessibilityIdentifier("composer.input")
        }
        .padding(.horizontal, 12).padding(.bottom, 4)
    }

    private func controls(compact: Bool) -> some View {
        HStack(spacing: 0) {
            Menu {
                if let limits = workspace.access?.uploads, workspace.canCreateThread, !transfer.blocked {
                    AttachmentActions(transfer: transfer, limits: limits)
                        .disabled(store.draft.attachments.count >= UploadLimits.attachmentCount)
                }
                if compact {
                    Button { page = .execution } label: { Label("权限与模式", systemImage: "shield") }
                    Button(action: toggleVoice) { Label(voice.recording ? "结束听写" : "设备端听写", systemImage: "mic") }
                        .disabled(composing || store.committing)
                }
                if let create, let project = workspace.project, project.archivedAt == nil, workspace.canCreateThread {
                    Button { create(project.id) } label: { Label("新建对话", systemImage: "square.and.pencil") }
                }
                if let info { Button(action: info) { Label("会话信息", systemImage: "info.circle") } }
                Button { page = .models } label: { Label("模型与推理", systemImage: "cpu") }
            } label: {
                Image(systemName: "plus").font(.system(size: 17, weight: .medium)).foregroundColor(theme.textPrimary)
                    .frame(width: 32, height: 32).background(Circle().fill(theme.surfaceElevated))
                    .frame(width: 42, height: 44)
            }.accessibilityLabel("更多输入操作").accessibilityIdentifier("composer.more")
            if !compact { permissionAction }
            if !compact || voice.recording || voice.waiting { microphoneAction }
            Spacer(minLength: 2)
            modelButton
            if let run = running {
                if store.draft.hasContent || composing {
                    Button("排队") { store.queue(in: address, after: run) }
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(store.canQueue && !blocked ? theme.accent : theme.textTertiary)
                        .frame(width: 44, height: 44).disabled(!store.canQueue || blocked)
                        .accessibilityLabel("加入队列").accessibilityIdentifier("composer.queue")
                }
                Button { store.interrupt(run, in: address) } label: {
                    if store.interrupting != nil { ProgressView().frame(width: 44, height: 44) }
                    else { roundIcon("stop.fill", color: theme.dangerRed) }
                }
                .disabled(store.interrupting != nil)
                .accessibilityLabel(store.interrupting == nil ? "中断当前运行" : "等待中断结果")
                .accessibilityIdentifier("composer.interrupt")
            } else {
                Button(action: send) {
                    if store.committing || store.sending != nil { ProgressView().frame(width: 44, height: 44) }
                    else { roundIcon("arrow.up", color: canSend ? theme.accent : theme.textTertiary.opacity(0.5)) }
                }
                .disabled(!canSend).accessibilityLabel("发送消息").accessibilityIdentifier("composer.send")
            }
        }.buttonStyle(.plain)
    }

    private var permissionAction: some View {
        let full = newProject == nil ? workspace.thread?.runtimeMode == RuntimeMode.fullAccess.rawValue : options.runtime == .fullAccess
        let plan = newProject == nil ? workspace.thread?.interactionMode == InteractionMode.plan.rawValue : options.interaction == .plan
        return Button { page = .execution } label: {
            Label("权限与模式", systemImage: plan ? "list.bullet.rectangle" : (full ? "shield.fill" : "shield.lefthalf.filled"))
                .labelStyle(.iconOnly).font(.system(size: 17)).foregroundColor(full ? theme.warningAmber : theme.textSecondary)
                .frame(width: 40, height: 44).contentShape(Rectangle())
        }
        .accessibilityIdentifier("composer.permissions")
    }

    private func toggleVoice() {
        if voice.recording || voice.waiting { voice.stop(); return }
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        voice.start(store: store, in: address)
    }

    private var microphoneAction: some View {
        Button(action: toggleVoice) {
            if voice.waiting { ProgressView().frame(width: 40, height: 44) }
            else {
                Label(voice.recording ? "结束听写" : "设备端听写", systemImage: voice.recording ? "waveform.circle.fill" : "mic")
                    .labelStyle(.iconOnly).font(.system(size: 17)).foregroundColor(voice.recording ? theme.dangerRed : theme.textSecondary)
                    .frame(width: 40, height: 44).contentShape(Rectangle())
            }
        }
        .disabled(composing || store.committing).accessibilityIdentifier("composer.mic")
    }

    private var modelButton: some View {
        Button { page = .models } label: {
            HStack(spacing: 4) {
                Text(selection?.model.split(separator: "/").last.map(String.init) ?? "选择模型").lineLimit(1).truncationMode(.middle)
                if let effort = reasoningLabel {
                    Text(effort).foregroundColor(.purple).lineLimit(1).layoutPriority(1)
                }
                Image(systemName: "chevron.down").font(.caption2)
            }.font(.system(size: 13, weight: .medium)).frame(minHeight: 44).padding(.horizontal, 5)
        }
        .accessibilityIdentifier("composer.model")
    }

    private var reasoningLabel: String? {
        guard let selection else { return nil }
        if let descriptor = workspace.catalog?.reasoning(for: selection, in: cwd).first {
            return descriptor.selectedChoice(for: selection)?.label
        }
        return selection.value(for: "reasoningEffort") ?? selection.value(for: "reasoning_effort")
    }

    @ViewBuilder
    private var commandSuggestions: some View {
        let text = store.draft.text
        if !composing, text.hasPrefix("/"), !text.contains(where: \.isWhitespace),
           workspace.livePhase == .synchronized, let provider = workspace.catalog?.provider(for: selection) {
            let matches = provider.commands(in: cwd).filter { $0.token.lowercased().hasPrefix(text.lowercased()) }
            if !matches.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack {
                        ForEach(matches) { command in
                            Button { store.edit(command.token + " ", in: address) } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(command.token).font(.subheadline.weight(.medium)).foregroundColor(theme.accent)
                                    if let description = command.description { Text(description).lineLimit(1) }
                                }.frame(maxWidth: 180, minHeight: 40, alignment: .leading)
                                    .padding(.horizontal, 10).padding(.vertical, 4)
                                    .background(RoundedRectangle(cornerRadius: 12).fill(theme.surfaceElevated))
                            }
                        }
                    }
                }
            }
        }
    }

    private func roundIcon(_ symbol: String, color: Color) -> some View {
        Image(systemName: symbol).font(.system(size: 16, weight: .bold)).foregroundColor(.white)
            .frame(width: 36, height: 36).background(Circle().fill(color)).frame(width: 44, height: 44)
    }

    private func send() {
        guard let project = newProject else { store.submit(in: address); return }
        guard let model = store.pendingLaunch?.modelSelection ?? selection else { page = .models; return }
        Task {
            if await store.launch(project: project.id, model: model, runtime: options.runtime,
                                  interaction: options.interaction, perform: workspace.launch) { created?() }
        }
    }

    private func pendingLaunch(_ command: ThreadLaunch) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("首条消息待核对").font(.subheadline.weight(.medium))
            Text(verbatim: command.initialMessage.text).lineLimit(4).textSelection(.enabled)
            ForEach(command.initialMessage.attachments) { item in Label(item.name, systemImage: "paperclip") }
            Button("核对并继续创建", action: send).disabled(!workspace.canCreateThread || store.committing)
                .buttonStyle(.bordered).accessibilityIdentifier("new.verify")
            if let profile = workspace.active {
                Button("保留待核对记录，另建对话") { Task { await store.startAnotherThread(profile: profile) } }
                    .disabled(store.committing).accessibilityIdentifier("new.setAside")
            }
        }.padding(14).frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 18).fill(theme.composerBackground))
    }

    private func pendingRow(_ command: MessageDispatch) -> some View {
        let id = command.messageId
        return HStack(spacing: 8) {
            if store.pending.count > 1 {
                Menu {
                    ForEach(store.pending, id: \.messageId) { item in
                        Button { selected = item.messageId } label: { Text(verbatim: item.text.isEmpty ? (item.attachments.first?.name ?? "附件") : String(item.text.prefix(48))) }
                    }
                } label: {
                    Label("\(store.pending.count)", systemImage: "tray.full")
                }
                .accessibilityLabel("选择待核对消息")
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(pendingStatus(id)).fontWeight(.medium)
                Text(verbatim: command.text.isEmpty ? command.attachments.map(\.name).joined(separator: "、") : command.text).lineLimit(1).privacySensitive()
            }
            Spacer(minLength: 0)
            if store.checking == id || store.sending == id {
                ProgressView()
            } else if store.retryable == id {
                Button(command.dispatchMode.type == .queueAfterActive ? "重新排队" : "原样重试") { store.retry(id) }
                    .disabled(!store.canDispatch(command)).accessibilityIdentifier("composer.retry")
            } else {
                Button("核对") { store.verify(id) }
                    .disabled(!store.canCheck).accessibilityIdentifier("composer.verify")
            }
        }
        .frame(minHeight: 44)
    }

    private func pendingStatus(_ id: MessageID) -> String {
        if store.checking == id { return "正在核对历史" }
        if store.sending == id { return "发送中" }
        if store.delivered == id { return "已送达" }
        if store.retryable == id { return "历史中未找到 · 待核对" }
        return store.submitted.contains(id) ? "已提交 · 待核对" : "待核对"
    }
}
