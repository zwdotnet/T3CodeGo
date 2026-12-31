import AgentAppCore
import SwiftUI
import T3ClientCore

@MainActor
struct InteractionBar: View {
    @ObservedObject var store: InteractionStore
    let openRequests: () -> Void
    let openQueue: () -> Void

    var body: some View {
        HStack(spacing: 20) {
            if !store.requests.isEmpty {
                Button(action: openRequests) {
                    Label("待处理 \(store.requests.count)", systemImage: "questionmark.bubble")
                        .frame(minHeight: 44)
                }
                .accessibilityIdentifier("interactions.requests")
            }
            if !store.queue.isEmpty || !store.detachedEdits.isEmpty {
                Button(action: openQueue) {
                    Label(store.queue.isEmpty ? "待取回的编辑" : "队列 \(store.queue.count)", systemImage: "list.number")
                        .frame(minHeight: 44)
                }
                .accessibilityIdentifier("interactions.queue")
            }
            if store.needsDetails && store.requests.isEmpty && store.queue.isEmpty {
                Button("核对待处理项", action: openRequests).frame(minHeight: 44)
                    .accessibilityIdentifier("interactions.missing")
            }
        }
        .font(.footnote.weight(.medium))
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

@MainActor
struct InteractionPanel: View {
    @ObservedObject var store: InteractionStore
    let showsQueue: Bool
    let workspace: WorkspaceStore
    @Environment(\.dismiss) private var dismiss
    @State private var cancelling: QueuedMessage?

    var body: some View {
        NavigationView {
            Form {
                if !store.connected { Label("等待重新同步", systemImage: "arrow.triangle.2.circlepath") }
                else if !store.canOperate { Label("当前线程只读", systemImage: "lock") }
                if let notice = store.notice { Text(notice).foregroundColor(.secondary) }
                if showsQueue { queuedItems } else { pendingItems }
            }
            .privacySensitive()
            .navigationTitle(showsQueue ? "消息队列" : "待处理请求")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { store.check() } label: {
                        if store.checking { ProgressView() } else { Image(systemName: "arrow.clockwise") }
                    }
                    .accessibilityLabel("核对最新状态").accessibilityIdentifier("interactions.refresh")
                    .disabled(!store.connected || store.checking)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }.accessibilityIdentifier("interactions.done")
                }
            }
            .alert(item: $cancelling) { item in
                Alert(title: Text("撤回这条排队消息？"), message: Text(verbatim: String((item.text ?? "").prefix(100))),
                      primaryButton: .destructive(Text("撤回")) { submit(item.cancel()) },
                      secondaryButton: .cancel(Text("取消")))
            }
        }
        .navigationViewStyle(.stack)
    }

    private func submit(_ command: InteractionCommand?) {
        guard let command, let scope = store.scope else { return }
        store.submit(command, in: scope)
    }

    @ViewBuilder
    private var queuedItems: some View {
        if store.queue.isEmpty && store.detachedEdits.isEmpty && store.notice == nil {
            Text("队列为空").foregroundColor(.secondary)
        }
        ForEach(store.queue) { item in
            Section(header: Text(position(item))) {
                if let text = item.text {
                    Text(verbatim: text).textSelection(.enabled)
                        .foregroundColor(store.local.edits[item.id] == nil ? .primary : .secondary)
                    if !item.attachments.isEmpty {
                        Label(item.attachments.map(\.name).joined(separator: "、"), systemImage: "paperclip")
                            .font(.footnote).foregroundColor(.secondary)
                    }
                    if let edit = store.local.edits[item.id] {
                        editor(edit, current: item)
                    } else if store.local.attempts[.queue(item.id)] == nil {
                        HStack {
                            SendQueuedMessageButton(store: store, item: item, prefix: "queue")
                            if item.canEdit {
                                Button("编辑") { store.beginEditing(item) }
                                    .accessibilityIdentifier("queue.edit.\(item.id.rawValue)")
                            }
                            Spacer()
                            Button("撤回", role: .destructive) { cancelling = item }
                                .accessibilityIdentifier("queue.cancel.\(item.id.rawValue)")
                        }
                        .buttonStyle(.borderless).disabled(!store.canAct(.queue(item.id)))
                    }
                    InteractionProgress(store: store, id: .queue(item.id))
                } else { Text("正在核对排队消息…").foregroundColor(.secondary) }
            }
        }
        ForEach(store.detachedEdits, id: \.original.id) { edit in
            Section(header: Text("本机保留的编辑")) {
                Text(verbatim: edit.text).textSelection(.enabled)
                InteractionProgress(store: store, id: .queue(edit.original.id))
                Button("丢弃编辑", role: .destructive) { store.discardEdit(edit.original.id) }
                    .disabled(store.local.attempts[.queue(edit.original.id)] != nil)
            }
        }
    }

    private func position(_ item: QueuedMessage) -> String {
        if item.sendingWhenReady { return "就绪后立即发送" }
        let place = item.position.map { "第 \($0) 位" } ?? "排队中"
        return item.held ? place + " · 已暂停" : place
    }

    @ViewBuilder
    private func editor(_ edit: InteractionStore.QueueEdit, current item: QueuedMessage) -> some View {
        let enabled = store.canAct(.queue(item.id))
        let changed = !edit.original.sameRevision(as: item)
        if changed {
            Text("电脑上的内容已变更。可复制下方编辑，再根据最新内容修改。")
                .font(.footnote).foregroundColor(.orange)
            Text(verbatim: edit.text).textSelection(.enabled)
        } else {
            Text("修改后的消息").font(.footnote.weight(.medium))
            TextEditor(text: Binding(get: { store.local.edits[item.id]?.text ?? "" },
                                     set: { store.edit($0, for: item.id) }))
                .frame(height: 108).disabled(!enabled)
                .padding(8).overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.accentColor.opacity(0.4)))
                .accessibilityLabel("排队消息内容").accessibilityIdentifier("queue.input.\(item.id.rawValue)")
        }
        HStack {
            Button("放弃编辑") { store.discardEdit(item.id) }
                .disabled(store.local.attempts[.queue(item.id)] != nil)
            Spacer()
            if changed {
                Button("重新编辑") { store.beginEditing(item) }.disabled(!enabled || !item.canEdit)
            } else {
                Button("保存") { submit(edit.original.edit(edit.text)) }
                    .disabled(!enabled || edit.original.text == edit.text || edit.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("queue.save.\(item.id.rawValue)")
            }
        }
        .buttonStyle(.borderless)
    }

    @ViewBuilder
    private var pendingItems: some View {
        if store.requests.isEmpty && store.notice == nil {
            Text(store.needsDetails ? "待核对请求详情" : "没有待处理的请求").foregroundColor(.secondary)
        }
        ForEach(store.requests) { request in
            Section(header: Text(request.isQuestion ? "提问" : "审批")) {
                RequestContent(store: store, request: request, workspace: workspace)
                InteractionProgress(store: store, id: .request(request.id))
            }
        }
    }

}

@MainActor
struct InteractionProgress: View {
    @ObservedObject var store: InteractionStore
    let id: InteractionID

    var body: some View {
        if let attempt = store.local.attempts[id] {
            HStack {
                switch attempt.phase {
                case .submitting:
                    ProgressView()
                    Text("正在提交…")
                case .submitted, .uncertain:
                    Text(attempt.phase == .submitted ? "已提交，等待确认" : "结果待核对")
                    Spacer()
                    Button("核对") { store.check() }.disabled(!store.connected || store.checking)
                        .accessibilityIdentifier("interactions.check")
                case .retryable:
                    Text("目标仍待处理")
                    Spacer()
                    Button("原样重试") {
                        if let scope = store.scope { store.retry(id, in: scope) }
                    }
                    .disabled(!store.canOperate || store.checking).accessibilityIdentifier("interactions.retry")
                }
            }
            .font(.subheadline)
        }
    }
}

@MainActor
struct InlineRequest: View {
    @ObservedObject var store: InteractionStore
    let workspace: WorkspaceStore
    let id: String
    let theme: AppTheme

    var body: some View {
        if let request = store.requests.first(where: { $0.id == id }) {
            VStack(alignment: .leading, spacing: 12) {
                Label(request.isQuestion ? "需要你补充信息" : "等待审批", systemImage: request.isQuestion ? "questionmark.bubble" : "shield")
                    .font(.subheadline.weight(.semibold)).foregroundColor(theme.accent)
                RequestContent(store: store, request: request, workspace: workspace)
                InteractionProgress(store: store, id: .request(id))
            }
            .padding(14).frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 18).fill(theme.surface))
            .overlay(RoundedRectangle(cornerRadius: 18).stroke(theme.border))
        }
    }
}

@MainActor
private struct SendQueuedMessageButton: View {
    @ObservedObject var store: InteractionStore
    let item: QueuedMessage
    let prefix: String

    var body: some View {
        if item.canEdit && !item.sendingWhenReady && store.local.edits[item.id] == nil {
            Button("立即发送") { store.sendNow(item) }
                .accessibilityIdentifier(prefix + ".sendNow." + item.id.rawValue)
        }
    }
}

@MainActor
struct InlineQueue: View {
    @ObservedObject var store: InteractionStore
    let item: QueuedMessage
    let open: () -> Void
    let theme: AppTheme
    @State private var confirming = false

    var body: some View {
        let pending = InteractionID.queue(item.id)
        VStack(alignment: .trailing, spacing: 4) {
            HStack(spacing: 5) {
                Image(systemName: "clock").foregroundColor(theme.warningAmber)
                if item.sendingWhenReady { Text("就绪后立即发送") }
                else { Text(item.held ? "排队已暂停" : item.position.map { "排队中 · 第 \($0) 位" } ?? "排队中") }
            }.foregroundColor(theme.textSecondary)
            if store.local.attempts[pending] != nil {
                InteractionProgress(store: store, id: pending)
            } else if store.canOperate {
                HStack(spacing: 10) {
                    SendQueuedMessageButton(store: store, item: item, prefix: "inline")
                    if item.canEdit {
                        Button {
                            if store.local.edits[item.id] == nil { store.beginEditing(item) }
                            open()
                        } label: { Label("编辑", systemImage: "pencil") }
                        .accessibilityIdentifier("inline.edit." + item.id.rawValue)
                    }
                    Button("撤回") { confirming = true }.tint(theme.textSecondary)
                        .accessibilityIdentifier("inline.cancel." + item.id.rawValue)
                }
                .buttonStyle(.bordered).buttonBorderShape(.capsule).controlSize(.small)
                .disabled(!store.canAct(pending))
            }
        }
        .font(.footnote).frame(maxWidth: .infinity, alignment: .trailing)
        .alert("撤回这条排队消息？", isPresented: $confirming) {
            Button("取消", role: .cancel) {}
            Button("撤回", role: .destructive) {
                if let scope = store.scope, let command = item.cancel() { store.submit(command, in: scope) }
            }
        } message: { Text(verbatim: String((item.text ?? "").prefix(100))) }
    }
}
