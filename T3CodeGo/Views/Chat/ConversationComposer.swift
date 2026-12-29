import AgentAppCore
import SwiftUI
import T3ClientCore
import UIKit

@MainActor
struct ConversationComposer: View {
    @ObservedObject var store: ComposerStore
    let address: DeliveryScope
    let readOnly: Bool
    let runMessage: MessageID?
    let theme: AppTheme
    @State private var height: CGFloat = 36
    @State private var composing = false
    @State private var selected: MessageID?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if store.storageIssue {
                HStack {
                    Text("本机发件箱读写失败，请检查可用空间。")
                    Spacer()
                    Button("重试", action: store.retryStorage)
                }
                .foregroundColor(theme.dangerRed)
            }
            if let issue = store.issue {
                Text(issue.localizedDescription).foregroundColor(theme.warningAmber)
            }
            if let pending = store.pending.first(where: { $0.messageId == selected }) ?? store.pending.last {
                pendingRow(pending)
            } else if let id = store.delivered, runMessage == nil || runMessage == id {
                Label("已送达", systemImage: "checkmark.circle")
                    .foregroundColor(theme.textSecondary).accessibilityIdentifier("composer.delivered")
            }
            if readOnly || store.availability == .readOnly {
                Label("只读授权", systemImage: "lock")
            } else if store.availability == .archived {
                Label("已归档", systemImage: "archivebox")
            } else if store.restored {
                HStack(alignment: .bottom, spacing: 6) {
                    editor
                    if let run = store.interruptible {
                        Button { store.queue(in: address, after: run) } label: {
                            Text("排队").font(.body.weight(.medium))
                                .foregroundColor(store.canQueue && !composing ? theme.accent : theme.textTertiary)
                                .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                        }
                        .disabled(!store.canQueue || composing)
                        .accessibilityLabel("加入队列").accessibilityIdentifier("composer.queue")
                        Button { store.interrupt(run, in: address) } label: {
                            if store.interrupting != nil { ProgressView().frame(width: 44, height: 44) }
                            else { icon("stop.circle.fill").foregroundColor(theme.dangerRed) }
                        }
                        .disabled(store.interrupting != nil)
                        .accessibilityLabel(store.interrupting == nil ? "中断当前运行" : "等待中断结果")
                        .accessibilityIdentifier("composer.interrupt")
                    } else {
                        Button { store.submit(in: address) } label: {
                            if store.committing || store.sending != nil { ProgressView().frame(width: 44, height: 44) }
                            else { icon("arrow.up.circle.fill").foregroundColor(store.canSend && !composing ? theme.accent : theme.textTertiary) }
                        }
                        .disabled(!store.canSend || composing)
                        .accessibilityLabel("发送消息").accessibilityIdentifier("composer.send")
                    }
                }
            }
        }
        .font(.footnote)
        .foregroundColor(theme.textSecondary)
        .padding(.leading, 16).padding(.trailing, 12).padding(.bottom, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func icon(_ name: String) -> some View {
        Image(systemName: name).font(.system(size: 32))
            .frame(width: 44, height: 44).contentShape(Rectangle())
    }

    private var placeholder: String {
        switch store.availability {
        case .syncing: return "同步中，可编辑草稿"
        case .offline: return "离线草稿"
        case .busy: return "编辑下一条消息"
        default: return "输入消息"
        }
    }

    private var editor: some View {
        ZStack(alignment: .leading) {
            if store.draft.text.isEmpty && !composing {
                Text(placeholder).font(.body).foregroundColor(theme.textTertiary).lineLimit(1).allowsHitTesting(false)
            }
            MessageEditor(text: Binding(get: { store.draft.text }, set: { store.edit($0, in: address) }),
                          height: $height, composing: $composing, theme: theme)
                .frame(height: height).clipped()
                .accessibilityIdentifier("composer.input")
        }
        .padding(.horizontal, 14).padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 21, style: .continuous).fill(theme.composerBackground))
        .overlay(RoundedRectangle(cornerRadius: 21, style: .continuous).stroke(theme.border, lineWidth: 0.5))
    }

    private func pendingRow(_ command: MessageDispatch) -> some View {
        let id = command.messageId
        return HStack(spacing: 8) {
            if store.pending.count > 1 {
                Menu {
                    ForEach(store.pending, id: \.messageId) { item in
                        Button { selected = item.messageId } label: { Text(verbatim: String(item.text.prefix(48))) }
                    }
                } label: {
                    Label("\(store.pending.count)", systemImage: "tray.full")
                }
                .accessibilityLabel("选择待核对消息")
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(pendingStatus(id)).fontWeight(.medium)
                Text(verbatim: command.text).lineLimit(1).privacySensitive()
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

/// iOS 15 原生多行输入，使用实际可用宽度测量。中文候选仍在组合时保留 UIKit 的选区。
@MainActor
struct MessageEditor: UIViewRepresentable {
    @Binding var text: String
    @Binding var height: CGFloat
    @Binding var composing: Bool
    let theme: AppTheme

    final class Editor: UITextView {
        var widthChanged: ((UITextView) -> Void)?
        private var measuredWidth: CGFloat = 0

        override func layoutSubviews() {
            super.layoutSubviews()
            guard bounds.width > 0, abs(measuredWidth - bounds.width) > 0.5 else { return }
            measuredWidth = bounds.width
            widthChanged?(self)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> Editor {
        makeEditor(coordinator: context.coordinator)
    }

    func makeEditor(coordinator: Coordinator) -> Editor {
        let view = Editor()
        view.delegate = coordinator
        view.accessibilityIdentifier = "composer.input"
        view.accessibilityLabel = "消息内容"
        view.font = .preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.backgroundColor = .clear
        view.textContainerInset = UIEdgeInsets(top: 7, left: 0, bottom: 7, right: 0)
        view.textContainer.lineFragmentPadding = 0
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.widthChanged = { [weak coordinator] view in coordinator?.measure(view) }
        return view
    }

    func updateUIView(_ view: Editor, context: Context) {
        context.coordinator.owner = self
        view.textColor = UIColor(theme.textPrimary)
        view.tintColor = UIColor(theme.accent)
        if view.markedTextRange == nil, view.text != text {
            view.text = text
            context.coordinator.measure(view)
        }
    }

    static func dismantleUIView(_ view: Editor, coordinator: Coordinator) {
        view.delegate = nil
        view.widthChanged = nil
    }

    @MainActor
    final class Coordinator: NSObject, UITextViewDelegate {
        var owner: MessageEditor
        private var nextHeight: CGFloat = 36

        init(_ owner: MessageEditor) { self.owner = owner }

        func textViewDidChange(_ textView: UITextView) {
            owner.composing = textView.markedTextRange != nil
            if !owner.composing { owner.text = textView.text ?? "" }
            measure(textView)
        }

        func measure(_ view: UITextView) {
            guard view.bounds.width > 0 else { return }
            let fitting = view.sizeThatFits(CGSize(width: view.bounds.width, height: .greatestFiniteMagnitude))
            let value = min(132, max(36, ceil(fitting.height)))
            view.showsVerticalScrollIndicator = fitting.height > 132
            guard value != nextHeight else { return }
            nextHeight = value
            DispatchQueue.main.async { [weak self] in
                guard let self, self.nextHeight == value else { return }
                self.owner.height = value
            }
        }
    }
}
