import SwiftUI
import T3ClientCore

@MainActor
struct RequestContent: View {
    @ObservedObject var store: InteractionStore
    let request: PendingRequest
    let workspace: WorkspaceStore
    @State private var transferring = Set<String>()

    private var reply: InteractionStore.Reply { store.reply(to: request) }
    private var enabled: Bool { store.canAct(.request(request.id)) && reply.original == request }

    var body: some View {
        switch request.mode {
        case .live:
            Label("实时答复", systemImage: "bolt").font(.footnote).foregroundColor(.secondary)
        case .message:
            Label("电脑会把答复作为消息发送", systemImage: "bubble.left").font(.footnote).foregroundColor(.secondary)
        case .unavailable(let reason):
            Label(reason, systemImage: "info.circle").foregroundColor(.secondary)
        }
        if reply.original != request {
            previousReply
        } else if let prompt = request.approval {
            approval(prompt)
        } else if request.isQuestion {
            questions
        }
    }

    @ViewBuilder
    private var previousReply: some View {
        Text("请求内容或答复方式已更新。请核对之前填写的内容。")
            .font(.footnote).foregroundColor(.orange)
        if !reply.feedback.isEmpty { Text(verbatim: reply.feedback).textSelection(.enabled) }
        ForEach(reply.original.questions) { question in
            if let draft = reply.answers[question.id] {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: question.question).font(.subheadline.weight(.medium))
                    Text(verbatim: draft.text.isEmpty ? draft.selections.joined(separator: "、") : draft.text)
                        .textSelection(.enabled)
                }
            }
        }
        Button("清除旧输入并查看最新请求") { store.discardReply(request.id) }
    }

    @ViewBuilder
    private func approval(_ prompt: ApprovalPrompt) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: approvalTitle(prompt)).font(.headline)
            if let text = prompt.prompt { Text(verbatim: text).textSelection(.enabled) }
            if let reason = prompt.reason, reason != prompt.prompt {
                Text(verbatim: reason).foregroundColor(.secondary).textSelection(.enabled)
            }
            if let source = prompt.fullAccessOverride {
                Text(source == "ask_rule" ? "已命中需要询问的规则" : "提供方要求单独确认")
                    .font(.footnote).foregroundColor(.orange)
            }
            if let hooks = prompt.pushHooks {
                Text(verbatim: "分支 · " + hooks.branch)
                Text(verbatim: (hooks.files + hooks.commands.map { $0.name + " · " + $0.command }).joined(separator: "\n"))
                    .font(.system(.footnote, design: .monospaced)).textSelection(.enabled)
            }
        }
        if request.mode == .live {
            if request.supportsFeedback {
                TextField("拒绝理由（可选）", text: Binding(get: { reply.feedback }, set: { value in
                    var next = reply
                    next.feedback = value
                    store.updateReply(next)
                }))
                .accessibilityIdentifier("approval.feedback.\(request.id)").disabled(!enabled)
            }
            ForEach(prompt.choices) { choice in
                Button {
                    let feedback = choice.decision == "decline" ? reply.feedback : ""
                    submit(request.decide(choice, feedback: feedback))
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: choice.label).fontWeight(.medium)
                        if let warning = choice.warning {
                            Label(warning, systemImage: "exclamationmark.triangle")
                                .font(.footnote).foregroundColor(.orange)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }
                .disabled(!enabled).accessibilityIdentifier("approval.\(request.id).\(choice.id)")
            }
        }
    }

    private func approvalTitle(_ prompt: ApprovalPrompt) -> String {
        let name: String
        switch prompt.requestKind {
        case "command": name = "执行命令"
        case "file-change": name = "修改文件"
        case "file-read": name = "读取文件"
        case "mcp-elicitation": name = "工具请求"
        default: name = "申请权限"
        }
        return prompt.appName.map { name + " · " + $0 } ?? name
    }

    @ViewBuilder
    private var questions: some View {
        let available = request.mode == .live || request.mode == .message
        ForEach(request.questions) { question in
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: question.header).font(.headline)
                Text(verbatim: question.question).textSelection(.enabled)
                Text(requirement(question)).font(.footnote).foregroundColor(.secondary)
            }
            if available {
                ForEach(Array(question.options.enumerated()), id: \.offset) { index, option in
                    Button { change(question) { $0.select(option, in: question) } } label: {
                        optionLabel(option, in: question)
                    }
                    .disabled(!enabled)
                    .accessibilityIdentifier("question.\(request.id).\(question.id).\(index)")
                    .accessibilityAddTraits(answer(question).selections.contains(option.id) ? .isSelected : [])
                }
                if let scope = store.scope, workspace.access?.uploads.questions == true || reply.attachments[question.id]?.isEmpty == false {
                    QuestionFiles(workspace: workspace, scope: scope, files: reply.attachments[question.id] ?? [],
                                  append: { item in updateFiles(question.id) { $0.append(item) } },
                                  remove: { id in updateFiles(question.id) { $0.removeAll { $0.id == id } } },
                                  busy: { active in
                                      if active { transferring.insert(question.id) }
                                      else { transferring.remove(question.id) }
                                  })
                        .disabled(!enabled)
                }
                if question.acceptsText {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(question.options.isEmpty ? "填写答复" : "或自定义答复")
                            .font(.subheadline).foregroundColor(.secondary)
                        TextEditor(text: Binding(get: { answer(question).text }, set: { value in
                            change(question) { $0.write(value, in: question) }
                        }))
                        .frame(height: 80).disabled(!enabled)
                        .accessibilityLabel(question.header).accessibilityIdentifier("question.input.\(request.id).\(question.id)")
                    }
                }
            }
        }
        if available {
            Button(request.mode == .message ? "以消息形式答复" : "提交答复") {
                submit(request.answer(reply.answers, attachments: reply.attachments))
            }
                .disabled(!enabled || !transferring.isEmpty || !request.canAnswer(reply.answers))
                .accessibilityIdentifier("question.submit.\(request.id)")
        }
    }

    private func updateFiles(_ id: String, change: (inout [MessageDispatch.Attachment]) -> Void) {
        guard enabled else { return }
        var next = reply
        change(&next.attachments[id, default: []])
        store.updateReply(next)
    }

    private func requirement(_ question: InputQuestion) -> String {
        let required = question.optional ? "可选" : "必填"
        if question.options.isEmpty { return required }
        if !question.multiple { return required + " · 单选" }
        let minimum = question.minSelections.map { " · 至少选 \($0) 项" } ?? ""
        return required + " · 多选" + minimum
    }

    private func optionLabel(_ option: InputQuestion.Option, in question: InputQuestion) -> some View {
        let selected = answer(question).selections.contains(option.id)
        let symbol = question.multiple ? (selected ? "checkmark.square.fill" : "square") : (selected ? "largecircle.fill.circle" : "circle")
        return HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: option.label).foregroundColor(.primary)
                if let detail = option.description { Text(verbatim: detail).font(.footnote).foregroundColor(.secondary) }
                if let preview = option.preview {
                    Text(verbatim: preview).font(.system(.footnote, design: .monospaced)).foregroundColor(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
    }

    private func answer(_ question: InputQuestion) -> QuestionDraft {
        reply.answers[question.id] ?? QuestionDraft(for: question)
    }

    private func change(_ question: InputQuestion, update: (inout QuestionDraft) -> Void) {
        var next = reply
        var draft = answer(question)
        update(&draft)
        next.answers[question.id] = draft
        store.updateReply(next)
    }

    private func submit(_ command: InteractionCommand?) {
        guard let command, let scope = store.scope else { return }
        store.submit(command, in: scope)
    }
}

@MainActor
private struct QuestionFiles: View {
    @ObservedObject var workspace: WorkspaceStore
    let scope: DeliveryScope
    let files: [MessageDispatch.Attachment]
    let append: (MessageDispatch.Attachment) -> Void
    let remove: (String) -> Void
    let busy: (Bool) -> Void
    @StateObject private var transfer = AttachmentTransferStore()

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let limits = workspace.access?.uploads, limits.questions {
                Menu { AttachmentActions(transfer: transfer, limits: limits) } label: {
                    Label("添加答题附件", systemImage: "paperclip").font(.footnote).frame(minHeight: 34)
                }.disabled(transfer.blocked || files.count >= UploadLimits.attachmentCount)
            }
            AttachmentTray(transfer: transfer, workspace: workspace, scope: scope, files: files, question: true,
                           append: append, remove: remove)
        }
        .onChange(of: transfer.blocked, perform: busy)
        .onDisappear { busy(false) }
    }
}
