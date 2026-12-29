import AgentAppCore
import SwiftUI
import T3ClientCore

struct UserMessageBubble: View {
    let text: String
    let width: CGFloat
    let theme: AppTheme

    var body: some View {
        let built = MarkdownRendererView.buildPlainLinkedNSAttributed(text, theme: theme, linkContext: .empty)
        SelectableRichTextView(
            attributedText: built.attributed, cacheKey: built.cacheKey,
            maxWidth: max(100, width - 72), shrinkToFitWidth: true, tintColor: UIColor(theme.accent)
        )
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(theme.userBubble))
        .frame(maxWidth: .infinity, alignment: .trailing)
    }
}

@MainActor
struct ThreadReaderView: View {
    let connection: UUID
    let window: ReadingWindow
    let theme: AppTheme
    let cached: Bool
    let onPosition: (ReadingPosition) -> Void
    @StateObject private var handle = ChatScrollHandle()
    @State private var measuredWidth: CGFloat?
    @State private var pinned = true
    private let inset: CGFloat = 18

    private var sessionKey: String { connection.uuidString + "/" + window.threadId.rawValue }

    var body: some View {
        VStack(spacing: 0) {
            if window.rows.isEmpty {
                Text("这个线程还没有消息")
                    .foregroundColor(theme.textSecondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                GeometryReader { proxy in
                    let width = measuredWidth ?? max(1, proxy.size.width - 2 * inset)
                    VirtualizedChatListView(
                        sessionKey: sessionKey, items: descriptors(width: width), scrollRequestId: 0,
                        scrollRequestAnimated: false, scrollRequestOnlyIfPinned: true,
                        initialMessageId: window.position.anchor,
                        backgroundColor: UIColor(theme.background), horizontalInset: inset, handle: handle,
                        onPinnedChanged: { pinned = $0 },
                        onReadingPositionChanged: { onPosition(ReadingPosition(pinned: $0, anchor: $1)) },
                        onReadingScrollChanged: { _ in }, onContentWidthChanged: { measuredWidth = $0 },
                        onBackgroundTap: {}
                    )
                }
            }
            Divider()
            HStack {
                Label(rangeDescription, systemImage: cached ? "internaldrive" : "text.bubble")
                    .font(.caption).foregroundColor(theme.textSecondary)
                    .accessibilityIdentifier("thread.range")
                Spacer()
                if !pinned {
                    Button { handle.scrollToBottom(animated: true) } label: {
                        Label("chat.bottom", systemImage: "arrow.down")
                    }
                    .font(.subheadline)
                    .accessibilityIdentifier("chat.bottom")
                }
            }
            .frame(minHeight: 44)
            .padding(.horizontal, inset)
        }
    }

    private var rangeDescription: String {
        let range = window.hasMore ? "最近 \(window.rows.count) 项" : "共 \(window.rows.count) 项"
        if cached {
            return "本机缓存 · " + range + " · " + window.fetchedAt.formatted(date: .numeric, time: .shortened)
        }
        return "只读 · " + range
    }

    private func descriptors(width: CGFloat) -> [ChatListRowDescriptor] {
        window.rows.map { row in
            var hasher = Hasher()
            hasher.combine(width)
            hasher.combine(theme.isDark)
            hasher.combine(row.text)
            hasher.combine(row.kind.rawValue)
            hasher.combine(row.status)
            hasher.combine(row.activityType)
            hasher.combine(row.exitCode)
            hasher.combine(row.streaming)
            return ChatListRowDescriptor(id: "body-" + row.id, contentSignature: hasher.finalize(),
                                         estimatedHeight: row.kind == .activity ? 42 : 88,
                                         topSpacing: row.kind == .activity ? 10 : 20) {
                AnyView(content(row, width: width))
            }
        }
    }

    @ViewBuilder
    private func content(_ row: ReadingItem, width: CGFloat) -> some View {
        switch row.kind {
        case .user:
            UserMessageBubble(text: row.text.isEmpty ? "附件消息" : row.text, width: width, theme: theme)
        case .assistant:
            MarkdownRendererView(markdown: row.text.isEmpty ? "暂时没有文字内容" : row.text,
                                 theme: theme, contentWidth: width)
        case .notice:
            Text(row.text).font(.footnote).foregroundColor(theme.textSecondary)
        case .activity:
            ActivitySummary(item: row, theme: theme)
        }
    }
}

private struct ActivitySummary: View {
    let item: ReadingItem
    let theme: AppTheme

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: item.activityType == "command_execution" ? "terminal" : "square.stack.3d.up")
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(name).fontWeight(.medium)
                    if let code = item.exitCode {
                        Text("退出码 \(code)").font(.caption)
                            .foregroundColor(code == 0 ? theme.textSecondary : .red)
                    } else if let status = item.status {
                        Text(status).font(.caption)
                    }
                }
                if !item.text.isEmpty {
                    Text(item.text).font(.footnote).lineLimit(3)
                }
            }
            Spacer(minLength: 0)
        }
        .font(.subheadline)
        .foregroundColor(theme.textSecondary)
        .padding(.vertical, 4)
    }

    private var name: String {
        switch item.activityType {
        case "reasoning": return "思考"
        case "command_execution": return "执行命令"
        case "file_change": return "文件变更"
        case "file_search": return "搜索文件"
        case "web_search": return "网页搜索"
        case "dynamic_tool": return "调用工具"
        case "handoff": return "移交线程"
        case "compaction": return "整理上下文"
        case "subagent": return "子代理"
        case "approval_request": return "审批请求"
        case "user_input_request": return "提问"
        case "todo_list": return "任务清单"
        case "checkpoint": return "检查点"
        case "error": return "执行错误"
        default: return item.activityType ?? "工具步骤"
        }
    }
}
