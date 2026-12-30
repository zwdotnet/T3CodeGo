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

/// 控制条保持在详情下方，列表以同一个行 ID 按实测高度差补偿偏移。
@MainActor
struct ProcessDisclosure<Details: View>: View {
    let title: String
    let expanded: Bool
    let theme: AppTheme
    let handle: ChatScrollHandle
    let identifier: String
    let toggle: () -> Void
    @ViewBuilder let details: () -> Details

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if expanded { details() }
            Button {
                handle.preserveAnchorOnNextResize()
                toggle()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "list.bullet")
                    Text(title)
                    Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.caption)
                }
                .font(.subheadline.weight(.medium))
                .foregroundColor(theme.textSecondary)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(Text(expanded ? "已展开" : "已折叠"))
            .accessibilityIdentifier(identifier)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

@MainActor
struct ThreadReaderView: View {
    let connection: UUID
    let window: ReadingWindow
    let theme: AppTheme
    let cached: Bool
    let canLoadHistory: Bool
    let loadingHistory: Bool
    let historyIssue: T3Error?
    let onEarlier: (_ automatic: Bool) -> Void
    let onPosition: (ReadingPosition) -> Void
    let workspace: WorkspaceStore
    let address: DeliveryScope
    @ObservedObject var interactions: InteractionStore
    let openQueue: () -> Void
    @StateObject private var handle = ChatScrollHandle()
    @State private var measuredWidth: CGFloat?
    @State private var pinned = true
    @State private var newMessages = false
    @State private var expandedGroups = Set<String>()
    private let inset: CGFloat = 18

    private var sessionKey: String { connection.uuidString + "/" + window.threadId.rawValue }

    var body: some View {
        VStack(spacing: 0) {
            if window.rows.isEmpty && (!window.hasMore || cached) && interactions.requests.isEmpty && interactions.queue.isEmpty {
                Text(cached ? "暂无已缓存的消息" : "发送第一条消息，开始对话")
                    .foregroundColor(theme.textSecondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                GeometryReader { proxy in
                    let width = measuredWidth ?? max(1, proxy.size.width - 2 * inset)
                    VirtualizedChatListView(
                        sessionKey: sessionKey, items: descriptors(width: width), scrollRequestId: 0,
                        scrollRequestAnimated: false, scrollRequestOnlyIfPinned: true,
                        initialMessageId: initialAnchor,
                        backgroundColor: UIColor(theme.background), horizontalInset: inset, handle: handle,
                        onPinnedChanged: { value in
                            pinned = value
                            if value { newMessages = false }
                        },
                        onReadingPositionChanged: { onPosition(ReadingPosition(pinned: $0, anchor: $1)) },
                        onReadingScrollChanged: { _ in }, onContentWidthChanged: { measuredWidth = $0 },
                        onBackgroundTap: {
                            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                        }, onNearTop: {
                            if canLoadHistory && window.hasMore && historyIssue == nil { onEarlier(true) }
                        }
                    )
                }
            }
        }
        .overlay(alignment: .bottom) {
            if !pinned {
                Button { handle.scrollToBottom(animated: true) } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "arrow.down")
                        if newMessages { Text("有新消息") }
                    }
                    .font(.subheadline.weight(.medium)).foregroundColor(theme.textPrimary)
                    .padding(.horizontal, 14).frame(height: 42)
                    .background(Capsule().fill(theme.floatSurface))
                    .overlay(Capsule().stroke(theme.border))
                    .shadow(color: .black.opacity(0.12), radius: 6, y: 2)
                }
                .accessibilityLabel(newMessages ? "有新消息" : "回到底部")
                .accessibilityIdentifier("chat.bottom").padding(.bottom, 10)
            }
        }
        .onChange(of: window.rows.last { $0.kind == .assistant || $0.kind == .user }) { message in
            if !pinned && !newMessages && message != nil { newMessages = true }
        }
    }

    private var initialAnchor: String? {
        guard let anchor = window.position.anchor, let index = window.rows.firstIndex(where: { $0.id == anchor }),
              window.rows[index].isProcessStep else { return window.position.anchor }
        var first = index
        while first > 0 && window.rows[first - 1].isProcessStep { first -= 1 }
        return window.rows[first].id
    }

    private var earlierControl: some View {
        VStack(spacing: 4) {
            if let historyIssue {
                Text(historyIssue.localizedDescription).font(.footnote).foregroundColor(theme.textSecondary)
            }
            if loadingHistory {
                ProgressView("正在加载历史…").frame(minHeight: 44)
            } else {
                Button(historyButtonTitle) { onEarlier(false) }
                    .frame(minHeight: 44)
                    .disabled(!canLoadHistory)
                    .accessibilityIdentifier("thread.earlier")
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var historyButtonTitle: String {
        switch historyIssue {
        case .historyBoundary, .threadMismatch: return "刷新线程"
        case nil: return "加载更早的消息"
        default: return "重试加载历史"
        }
    }

    private func descriptors(width: CGFloat) -> [ChatListRowDescriptor] {
        var result: [ChatListRowDescriptor] = []
        var style = Hasher()
        style.combine(width)
        style.combine(theme.isDark)
        style.combine(theme.typography.scaleLevel.rawValue)
        style.combine(theme.typography.fontStyle.rawValue)
        style.combine(theme.typography.oledDarkWeightStepDown)
        var visibleRequests = Set<String>()
        var visibleMessages = Set<MessageID>()
        if window.hasMore && !cached {
            var signature = style
            signature.combine(window.historyCursor)
            signature.combine(loadingHistory)
            signature.combine(canLoadHistory)
            signature.combine(historyIssue?.localizedDescription)
            // 翻页时更换入口 ID，让列表锚定原来可见的正文。
            result.append(ChatListRowDescriptor(id: "earlier-" + (window.rows.first?.id ?? ""),
                                                contentSignature: signature.finalize(), estimatedHeight: 44,
                                                topSpacing: 4, makeView: { AnyView(earlierControl) }))
        }
        var index = 0
        while index < window.rows.count {
            let start = index
            let row = window.rows[start]
            index += 1
            var signature = style
            if row.isProcessStep {
                while index < window.rows.count && window.rows[index].isProcessStep { index += 1 }
                let steps = Array(window.rows[start..<index])
                let expanded = expandedGroups.contains(row.id)
                signature.combine(expanded)
                for step in steps { step.hashContent(into: &signature) }
                result.append(ChatListRowDescriptor(id: "proc-" + row.id, contentSignature: signature.finalize(),
                                                    estimatedHeight: expanded ? 110 : 44, topSpacing: 18) {
                    AnyView(process(id: row.id, steps: steps, expanded: expanded))
                })
            } else {
                row.hashContent(into: &signature)
                if let id = row.requestId { visibleRequests.insert(id) }
                if row.kind == .user, let id = row.messageId { visibleMessages.insert(id) }
                if row.kind == .user || row.requestId != nil { signature.combine(window.interactionRevision) }
                signature.combine(cached && row.streaming)
                let followsProcess = start > 0 && window.rows[start - 1].isProcessStep
                result.append(ChatListRowDescriptor(id: "body-" + row.id, contentSignature: signature.finalize(),
                                                    estimatedHeight: 88, topSpacing: followsProcess ? 6 : 20) {
                    AnyView(content(row, width: width))
                })
            }
        }
        // 有些提供方仅在运行投影上返回队列和审批，正文首窗里还没有相应行。
        for item in interactions.queue where item.messageId.map({ !visibleMessages.contains($0) }) ?? true {
            var signature = style
            signature.combine(item.text)
            signature.combine(item.position)
            signature.combine(window.interactionRevision)
            result.append(ChatListRowDescriptor(id: "queued-" + item.id.rawValue, contentSignature: signature.finalize(),
                                                estimatedHeight: 110, topSpacing: 16) {
                AnyView(VStack(alignment: .trailing, spacing: 6) {
                    userMessage(item.text ?? "正在核对排队消息…", files: item.attachments, width: width)
                    InlineQueue(store: interactions, item: item, open: openQueue, theme: theme)
                })
            })
        }
        if interactions.requests.count == 1, let request = interactions.requests.first,
           !visibleRequests.contains(request.id) {
            var signature = style
            signature.combine(window.interactionRevision)
            result.append(ChatListRowDescriptor(id: "request-" + request.id, contentSignature: signature.finalize(),
                                                estimatedHeight: 210, topSpacing: 14) {
                AnyView(InlineRequest(store: interactions, workspace: workspace, id: request.id, theme: theme))
            })
        }
        return result
    }

    private func process(id: String, steps: [ReadingItem], expanded: Bool) -> some View {
        let title = steps.count == 1 ? steps[0].activityName : "\(steps.count) 个步骤"
        return ProcessDisclosure(title: title, expanded: expanded, theme: theme, handle: handle,
                                 identifier: "chat.process." + id, toggle: {
            if expanded { expandedGroups.remove(id) }
            else { expandedGroups.insert(id) }
        }) {
            ForEach(steps) { step in ActivitySummary(item: step, theme: theme) }
        }
    }

    @ViewBuilder
    private func content(_ row: ReadingItem, width: CGFloat) -> some View {
        switch row.kind {
        case .user:
            VStack(alignment: .trailing, spacing: 6) {
                userMessage(row.text, files: row.attachments ?? [], width: width)
                if let id = row.messageId, let item = interactions.queue.first(where: { $0.messageId == id }) {
                    InlineQueue(store: interactions, item: item, open: openQueue, theme: theme)
                }
            }
        case .assistant:
            VStack(alignment: .leading, spacing: 5) {
                MarkdownRendererView(markdown: row.text.isEmpty ? "暂时没有文字内容" : row.text,
                                     theme: theme, contentWidth: width, isStreaming: row.streaming && !cached)
                if !row.streaming, !row.text.isEmpty {
                    MessageActions(text: row.text, theme: theme)
                }
            }
        case .notice:
            Text(row.text).font(.footnote).foregroundColor(theme.textSecondary)
        case .activity:
            if let id = row.requestId, interactions.requests.contains(where: { $0.id == id }) {
                InlineRequest(store: interactions, workspace: workspace, id: id, theme: theme)
            } else { ActivitySummary(item: row, theme: theme) }
        }
    }

    @ViewBuilder
    private func userMessage(_ text: String, files: [QueuedAttachment], width: CGFloat) -> some View {
        if !text.isEmpty || files.isEmpty {
            UserMessageBubble(text: text.isEmpty ? "附件消息" : text, width: width, theme: theme)
        }
        ForEach(files) { file in
            AttachmentLink(workspace: workspace, scope: address, id: file.id, name: file.name, mimeType: file.mimeType)
        }
    }
}

private struct MessageActions: View {
    let text: String
    let theme: AppTheme
    @State private var sharing = false
    @State private var copied = false

    var body: some View {
        HStack(spacing: 2) {
            Button {
                UIPasteboard.general.string = text
                Haptic.light()
                copied = true
            } label: { Image(systemName: copied ? "checkmark" : "doc.on.doc").frame(width: 40, height: 38) }
            .accessibilityLabel("复制回复").accessibilityIdentifier("chat.reply.copy")
            .task(id: copied) {
                guard copied else { return }
                do { try await Task.sleep(nanoseconds: 1_500_000_000) } catch { return }
                copied = false
            }
            Button { sharing = true } label: { Image(systemName: "square.and.arrow.up").frame(width: 40, height: 38) }
                .accessibilityLabel("分享回复")
        }
        .font(.subheadline).foregroundColor(theme.textTertiary)
        .frame(maxWidth: .infinity, alignment: .trailing)
        .sheet(isPresented: $sharing) { ShareSheet(items: [text]) }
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
                    Text(item.activityName).fontWeight(.medium)
                    if let code = item.exitCode {
                        Text("退出码 \(code)").font(.caption)
                            .foregroundColor(code == 0 ? theme.textSecondary : .red)
                    } else if let status = item.activityStatus {
                        Text(status).font(.caption)
                    }
                }
                if !item.text.isEmpty {
                    Text(item.text).font(.footnote).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
        .font(.subheadline)
        .foregroundColor(theme.textSecondary)
        .padding(.vertical, 4)
    }
}

private extension ReadingItem {
    var isProcessStep: Bool {
        guard kind == .activity, status != "failed", (exitCode ?? 0) == 0 else { return false }
        switch activityType {
        case "approval_request", "user_input_request", "error": return false
        default: return true
        }
    }

    func hashContent(into signature: inout Hasher) {
        signature.combine(id)
        signature.combine(text)
        signature.combine(kind.rawValue)
        signature.combine(status)
        signature.combine(decision)
        signature.combine(activityType)
        signature.combine(exitCode)
        for item in attachments ?? [] {
            signature.combine(item.id)
            signature.combine(item.name)
        }
        signature.combine(streaming)
    }

    var activityStatus: String? {
        switch status {
        case "pending", "waiting": return "待处理"
        case "queued": return "排队中"
        case "running", "in_progress": return "进行中"
        case "resolved":
            switch decision {
            case "accept": return "已允许"
            case "acceptForSession": return "本次会话已允许"
            case "acceptAlways": return "已始终允许"
            case "decline": return "已拒绝"
            case "cancel": return "已取消"
            default: return "已答复"
            }
        case "completed": return "已完成"
        case "expired": return "已过期"
        case "failed": return "失败"
        case "cancelled": return "已取消"
        default: return status
        }
    }

    var activityName: String {
        switch activityType {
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
        default: return activityType ?? "工具步骤"
        }
    }
}
