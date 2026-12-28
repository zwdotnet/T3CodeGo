import AgentAppCore
import SwiftUI

@MainActor
struct ChatPreviewView: View {
    let conversation: PreviewConversation
    let theme: AppTheme
    @StateObject private var handle = ChatScrollHandle()
    @State private var isPinned = true
    @State private var target: ScrollToMessageRequest?
    @State private var expandedID: String?
    @State private var measuredWidth: CGFloat?
    private let inset: CGFloat = 18

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { proxy in
                let width = measuredWidth ?? max(1, proxy.size.width - 2 * inset)
                VirtualizedChatListView(
                    sessionKey: "preview-" + conversation.rawValue,
                    items: rows(width: width),
                    scrollRequestId: 0,
                    scrollRequestAnimated: false,
                    scrollRequestOnlyIfPinned: true,
                    scrollToMessageRequest: target,
                    backgroundColor: UIColor(theme.background),
                    horizontalInset: inset,
                    handle: handle,
                    onPinnedChanged: { isPinned = $0 },
                    onReadingScrollChanged: { _ in },
                    onContentWidthChanged: { measuredWidth = $0 },
                    onBackgroundTap: {}
                )
            }
            Divider()
            HStack {
                Button {
                    guard let first = conversation.messages.first else { return }
                    target = ScrollToMessageRequest(token: (target?.token ?? 0) + 1,
                                                    messageId: first.id, animated: false)
                } label: {
                    Label("chat.first", systemImage: "arrow.up.to.line")
                }
                .accessibilityIdentifier("chat.first")
                Spacer()
                if isPinned {
                    Text("\(conversation.messages.count) 条示例消息")
                        .font(.footnote)
                        .foregroundColor(theme.textSecondary)
                } else {
                    Button { handle.scrollToBottom(animated: true) } label: {
                        Label("chat.bottom", systemImage: "arrow.down")
                    }
                    .accessibilityIdentifier("chat.bottom")
                }
            }
            .font(.subheadline)
            .frame(minHeight: 48)
            .padding(.horizontal, inset)
        }
    }

    private func rows(width: CGFloat) -> [ChatListRowDescriptor] {
        var result: [ChatListRowDescriptor] = []
        var style = Hasher()
        style.combine(width)
        style.combine(theme.isDark)
        let signature = style.finalize()
        for message in conversation.messages {
            switch message {
            case .question(let id, let text):
                result.append(ChatListRowDescriptor(
                    id: "msg-" + id, contentSignature: signature, estimatedHeight: 54, topSpacing: 22,
                    makeView: { AnyView(question(text, width: width)) }
                ))
            case .answer(let id, let text, let steps):
                if !steps.isEmpty {
                    let expanded = expandedID == id
                    result.append(ChatListRowDescriptor(
                        id: "proc-" + id, contentSignature: expanded ? ~signature : signature,
                        estimatedHeight: expanded ? 110 : 44, topSpacing: 18,
                        makeView: { AnyView(process(id: id, steps: steps, expanded: expanded)) }
                    ))
                }
                result.append(ChatListRowDescriptor(
                    id: "body-" + id, contentSignature: signature,
                    estimatedHeight: steps.isEmpty ? 64 : 260, topSpacing: steps.isEmpty ? 18 : 6,
                    makeView: {
                        AnyView(MarkdownRendererView(markdown: text, theme: theme, contentWidth: width))
                    }
                ))
            }
        }
        return result
    }

    private func question(_ text: String, width: CGFloat) -> some View {
        let built = MarkdownRendererView.buildPlainLinkedNSAttributed(text, theme: theme, linkContext: .empty)
        return SelectableRichTextView(
            attributedText: built.attributed, cacheKey: built.cacheKey,
            maxWidth: max(100, width - 72), shrinkToFitWidth: true, tintColor: UIColor(theme.accent)
        )
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(theme.userBubble))
        .frame(maxWidth: .infinity, alignment: .trailing)
    }

    private func process(id: String, steps: [String], expanded: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if expanded {
                ForEach(steps, id: \.self) { step in
                    HStack {
                        Image(systemName: "checkmark.circle").accessibilityHidden(true)
                        Text(step)
                    }
                    .font(.subheadline)
                    .foregroundColor(theme.textSecondary)
                }
            }
            Button {
                handle.preserveAnchorOnNextResize()
                expandedID = expanded ? nil : id
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "list.bullet")
                    Text("\(steps.count) 个步骤")
                    Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.caption)
                }
                .font(.subheadline.weight(.medium))
                .foregroundColor(theme.textSecondary)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(Text(expanded ? "已展开" : "已折叠"))
            .accessibilityIdentifier("chat.process")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
