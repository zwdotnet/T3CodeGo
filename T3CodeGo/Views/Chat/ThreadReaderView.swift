import AgentAppCore
import SwiftUI
import T3ClientCore

struct UserMessageBubble: View {
    let text: String
    let width: CGFloat
    let theme: AppTheme
    var linkContext: LinkContext = .empty
    var onOpenURL: ((URL) -> Void)? = nil

    var body: some View {
        let built = MarkdownRendererView.buildPlainLinkedNSAttributed(text, theme: theme, linkContext: linkContext)
        SelectableRichTextView(
            attributedText: built.attributed, cacheKey: built.cacheKey,
            maxWidth: max(120, width - 44 - 32), shrinkToFitWidth: true, tintColor: UIColor(theme.accent),
            onOpenURL: onOpenURL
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
    let canLoadHistory: Bool
    let loadingHistory: Bool
    let historyIssue: T3Error?
    let onEarlier: (_ automatic: Bool) -> Void
    let onPosition: (ReadingPosition) -> Void
    let workspace: WorkspaceStore
    let address: DeliveryScope
    @ObservedObject var interactions: InteractionStore
    @ObservedObject var feedback: TurnFeedback
    let mediaReady: Bool
    let fileAccessDenied: Bool
    let pairAgain: () -> Void
    let openQueue: () -> Void
    @StateObject private var handle = ChatScrollHandle()
    @StateObject private var signatureCache = CompletedMessageSignatureCache()
    @State private var measuredWidth: CGFloat?
    @State private var pinned = true
    @State private var newMessages = false
    @State private var expandedGroups = Set<String>()
    @State private var previewImage: PreviewImagePayload?
    @State private var sheet: ChatModalSheet?
    @State private var linkTask: Task<Void, Never>?
    @State private var linkIssue: T3Error?
    @State private var openingThread = false
    private let inset: CGFloat = 18

    private var sessionKey: String { connection.uuidString + "/" + window.threadId.rawValue }

    var body: some View {
        VStack(spacing: 0) {
            if window.rows.allSatisfy(\.isHiddenInChat) && (!window.hasMore || cached) && interactions.requests.isEmpty && interactions.queue.isEmpty && runningSince == nil {
                Text(cached ? "暂无已缓存的消息" : emptyMessage)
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
        .onChange(of: sessionKey) { _ in
            signatureCache.clear()
            expandedGroups.removeAll()
            newMessages = false
            pinned = window.position.pinned
            cancelLink()
            linkIssue = nil
            sheet = nil
            previewImage = nil
        }
        .overlay(alignment: .top) {
            if linkTask != nil {
                HStack(spacing: 12) {
                    ProgressView()
                    Text(openingThread ? "正在查找会话…" : "正在下载文件…")
                    Button("取消", action: cancelLink)
                }
                .font(.subheadline).padding(.horizontal, 16).padding(.vertical, 10)
                .background(.regularMaterial, in: Capsule()).padding(.top, 8)
            }
        }
        .onDisappear { cancelLink() }
        .onChange(of: fileAccessDenied) { denied in
            if denied { previewImage = nil }
        }
        .fullScreenCover(item: $previewImage) { FullscreenImageViewer(payload: $0) }
        .sheet(item: $sheet) { selection in
            switch selection {
            case .step(let entry): ProcessStepDetailSheet(entry: entry, theme: theme)
            case .select(let payload): SelectableTextSheet(payload: payload, theme: theme)
            case .share(let text): ShareSheet(items: [text])
            case .table(let payload): FullscreenTableSheet(payload: payload, theme: theme, linkContext: address.chatLinkContext)
            case .browser(let request): InAppBrowserSheet(request: request, theme: theme)
            case .file(let file): DownloadedFileSheet(file: file)
            }
        }
        .alert(openingThread ? "无法打开会话" : "无法打开文件",
               isPresented: Binding(get: { linkIssue != nil }, set: { if !$0 { linkIssue = nil } })) {
            if linkIssue == .fileReadDenied { Button("重新配对", action: pairAgain) }
            Button("好", role: .cancel) { linkIssue = nil }
        } message: { Text(linkIssue?.localizedDescription ?? "") }
    }

    private var emptyMessage: String {
        workspace.thread?.isSubagent == true ? "子代理暂无消息" : "发送第一条消息，开始对话"
    }

    private var runningSince: Date? {
        guard !cached else { return nil }
        return window.runStartedAt ?? feedback.awaitingRunSince ?? feedback.sendingSince
    }

    private func cancelLink() {
        linkTask?.cancel()
        linkTask = nil
    }

    private func openLink(_ url: URL) {
        if LinkResolver.isWebURL(url), url.user == nil, url.password == nil, !ChatFileSource.isWebFile(url) {
            sheet = .browser(BrowserLaunchRequest(url: url))
            return
        }
        openResource(url, saveOnly: false)
    }

    private func openResource(_ url: URL, saveOnly: Bool) {
        guard linkTask == nil else { return }
        let isThread = url.scheme?.lowercased() == ThreadLink.scheme
        openingThread = isThread
        linkTask = Task {
            defer { if !Task.isCancelled { linkTask = nil } }
            do {
                if isThread {
                    try await workspace.openThreadLink(url, from: address)
                } else {
                    try await openFile(url, saveOnly: saveOnly)
                }
            } catch is CancellationError {
                return
            } catch {
                if !Task.isCancelled { linkIssue = error as? T3Error ?? .network }
            }
        }
    }

    private func openFile(_ url: URL, saveOnly: Bool) async throws {
        let source: ChatFileSource
        if ChatFileSource.isWebFile(url) {
            source = .web(url)
        } else {
            guard let path = MarkdownParser.threadFilePath(url) else { throw T3Error.fileUnavailable }
            guard !workspace.fileAccessDenied else { throw T3Error.fileReadDenied }
            source = .computer(path)
        }
        let file = try await workspace.download(source, in: address)
        defer { try? FileManager.default.removeItem(at: file) }
        try Task.checkCancellation()
        sheet = .file(try LocalPreview(file: file, name: source.name, saveOnly: saveOnly))
    }

    private var initialAnchor: String? {
        guard let anchor = window.position.anchor, let index = window.rows.firstIndex(where: { $0.id == anchor }) else { return nil }
        let row = window.rows[index]
        if row.isHiddenInChat {
            return window.rows[index...].first { !$0.isHiddenInChat }?.id
        }
        guard row.isProcessStep else { return anchor }
        var first = index
        while first > 0 {
            let previous = window.rows[first - 1]
            if previous.isHiddenInChat || (previous.kind == .user && !previous.isInherited && previous.messageId != nil &&
                interactions.queue.contains(where: { $0.messageId == previous.messageId })) {
                first -= 1
                continue
            }
            guard previous.isProcessStep, previous.runId == row.runId else { break }
            first -= 1
        }
        return window.rows[first...index].first { !$0.isHiddenInChat }?.id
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
        style.combine(fileAccessDenied)
        var visibleRequests = Set<String>()
        var queuedRows: [MessageID: ReadingItem] = [:]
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
        // 排队消息先从正文中取出，避免把同一轮的执行步骤切成两组。缓存和历史游标沿用原始顺序。
        let queuedIDs = Set(interactions.queue.compactMap(\.messageId))
        let rows: [ReadingItem]
        if queuedIDs.isEmpty && !window.rows.contains(where: \.isHiddenInChat) {
            rows = window.rows
        } else {
            rows = window.rows.filter { row in
                if row.kind == .user, !row.isInherited, let id = row.messageId, queuedIDs.contains(id) {
                    queuedRows[id] = row
                    return false
                }
                return !row.isHiddenInChat
            }
        }
        let running = runningSince
        let activeID = window.activeRunId?.rawValue
        let currentUser = window.runUserMessageId.flatMap { userID in
            rows.lastIndex { $0.kind == .user && $0.messageId == userID && !$0.isInherited }
        }
        let currentStep = rows.indices.last { index in
            let step = rows[index]
            guard running != nil, activeID != nil, step.isProcessStep, !step.isInherited else { return false }
            if let id = step.runId { return id == activeID }
            return currentUser.map { index > $0 } ?? false
        }
        var index = 0
        while index < rows.count {
            let start = index
            let row = rows[start]
            index += 1
            var signature = style
            if row.isProcessStep {
                while index < rows.count && rows[index].isProcessStep && rows[index].runId == row.runId {
                    index += 1
                }
                let steps = rows[start..<index]
                let expanded = expandedGroups.contains(row.id)
                let live = currentStep.map(steps.indices.contains) == true
                let status = live ? runningTitle(for: steps.last) : nil
                signature.combine(expanded)
                signature.combine(status)
                if live { signature.combine(running) }
                for step in steps {
                    let entry = signatureCache.entry(for: step)
                    signature.combine(entry.digest)
                    if entry.containsMedia { signature.combine(mediaReady) }
                }
                result.append(ChatListRowDescriptor(id: "proc-" + row.id, contentSignature: signature.finalize(),
                                                    estimatedHeight: expanded ? min(CGFloat(steps.count) * 34 + 48, 290) : 38,
                                                    topSpacing: 22) {
                    AnyView(process(id: row.id, steps: steps, status: status, expanded: expanded))
                })
            } else {
                let entry = signatureCache.entry(for: row)
                signature.combine(entry.digest)
                let showActions = window.finalReplyIDs.contains(row.id)
                signature.combine(showActions)
                if let id = row.requestId { visibleRequests.insert(id) }
                if row.kind == .user || row.requestId != nil { signature.combine(window.interactionRevision) }
                signature.combine(cached && row.streaming)
                if entry.containsMedia { signature.combine(mediaReady) }
                let followsProcess = start > 0 && rows[start - 1].isProcessStep
                result.append(ChatListRowDescriptor(id: "body-" + row.id, contentSignature: signature.finalize(),
                                                    estimatedHeight: entry.height + (showActions ? 28 : 0), topSpacing: followsProcess ? 10 : 22) {
                    AnyView(content(row, width: width, showActions: showActions))
                })
            }
        }
        if let running, currentStep == nil {
            let status = runningTitle(for: nil)
            var signature = style
            signature.combine(status)
            signature.combine(running)
            result.append(ChatListRowDescriptor(id: "__streaming_fallback__", contentSignature: signature.finalize(),
                                                estimatedHeight: 32, topSpacing: 16) {
                AnyView(HStack(spacing: 8) {
                    ProgressView().scaleEffect(0.7)
                    RunningStatusLabelView(startedAt: running, status: status, color: theme.textSecondary)
                        .accessibilityIdentifier("chat.running")
                    Spacer(minLength: 0)
                }.padding(.top, 2))
            })
        }
        // 队列按服务端位置排在执行状态下方。部分投影先到时，沿用正文行的附件与文本。
        for item in interactions.queue {
            let row = item.messageId.flatMap { queuedRows[$0] }
            let text = item.text ?? row?.text ?? "正在核对排队消息…"
            let files = item.attachments.isEmpty ? row?.attachments ?? [] : item.attachments
            var signature = style
            signature.combine(item)
            signature.combine(text)
            signature.combine(files)
            signature.combine(mediaReady)
            signature.combine(window.interactionRevision)
            let id = row.map { "body-" + $0.id } ?? "queued-" + item.id.rawValue
            result.append(ChatListRowDescriptor(id: id, contentSignature: signature.finalize(),
                                                estimatedHeight: files.isEmpty ? 110 : 214, topSpacing: 16) {
                AnyView(VStack(alignment: .trailing, spacing: 6) {
                    userMessage(text, files: files, width: width)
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

    private func runningTitle(for step: ReadingItem?) -> String {
        if feedback.stopping { return "正在中断" }
        if window.runStartedAt == nil && feedback.awaitingRunSince == nil { return "正在发送" }
        if window.pendingRequests > 0 || window.runStatus == "waiting" { return "等待答复" }
        if let step, step.activityType != "reasoning", step.status != "completed" { return "正在执行" }
        if window.rows.last(where: { $0.kind == .assistant })?.streaming == true { return "正在回复" }
        return "正在思考"
    }

    private func process(id: String, steps: ArraySlice<ReadingItem>, status: String?, expanded: Bool) -> some View {
        let reasoning = steps.filter { $0.activityType == "reasoning" }.map(\.text).joined(separator: "\n\n")
        let tools = steps.filter { $0.activityType != "reasoning" }.map { $0.toolCall(active: status != nil) }
        let start = steps.first?.startedAt.flatMap(SharedDateFormatters.parseISO8601)
        let end = steps.last?.completedAt.flatMap(SharedDateFormatters.parseISO8601)
        let duration = start.flatMap { beginning in end.map { $0.timeIntervalSince(beginning) } }
        let images = toolImages(steps)
        // 命令退出码仅影响展开后的单步。折叠标题由任务自己的终态决定。
        let issue = steps.last?.runIssue
        return VStack(alignment: .leading, spacing: 8) {
            ProcessGroupView(
                reasoning: reasoning, toolCalls: tools, isStreaming: status != nil,
                startedAt: runningSince, durationSeconds: duration, runningStatus: status ?? "正在思考",
                interrupted: issue == .interrupted, failed: issue == .failed,
                identifier: "chat.process." + id, isExpanded: expanded, theme: theme,
                onToggleExpand: {
                    handle.preserveAnchorOnNextResize()
                    if expanded { expandedGroups.remove(id) }
                    else { expandedGroups.insert(id) }
                }, onInspectEntry: { sheet = .step($0) }
            )
            if fileAccessDenied && steps.contains(where: { $0.viewedImagePath != nil }) {
                ImageAccessButton(theme: theme, pair: pairAgain)
            }
            if !images.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(images.indices, id: \.self) { index in
                            let item = images[index]
                            AuthenticatedRemoteImageView(
                                urlString: item.reference, theme: theme, cacheScope: item.cacheScope,
                                cacheNamespace: address.connectionId,
                                loadData: { _ in try await item.load() },
                                onPreview: { present($0, pages: images, index: index) }
                            )
                            .id(item.cacheScope + item.reference + (mediaReady ? "#online" : "#cache"))
                            .accessibilityLabel("预览工具图片")
                            .accessibilityIdentifier("chat.tool.image")
                        }
                    }
                }
            }
        }
    }

    private func toolImages(_ steps: ArraySlice<ReadingItem>) -> [GalleryImage] {
        var images: [GalleryImage] = []
        let scope = address.chatLinkContext.cacheScope
        for step in steps {
            if let path = step.viewedImagePath {
                guard !fileAccessDenied else { continue }
                images.append(GalleryImage(reference: path, cacheScope: scope, connection: address.connectionId) { [workspace, address] in
                    try await workspace.imageData(source: .file(path), in: address)
                })
            } else if let item = step.outputImageItem {
                for index in 0..<(step.outputImageCount ?? 0) {
                images.append(GalleryImage(reference: "tool:\(item.rawValue)/\(index)", cacheScope: scope, connection: address.connectionId) { [workspace, address] in
                        try await workspace.imageData(source: .toolOutput(item, index), in: address)
                    })
                }
            }
        }
        return images
    }

    @ViewBuilder
    private func content(_ row: ReadingItem, width: CGFloat, showActions: Bool) -> some View {
        switch row.kind {
        case .user:
            VStack(alignment: .trailing, spacing: 6) {
                userMessage(row.text, files: row.attachments ?? [], width: width)
            }
        case .assistant:
            VStack(alignment: .leading, spacing: 10) {
                if let files = row.attachments, !files.isEmpty {
                    attachments(files, alignment: .leading, width: width, markdown: row.text)
                }
                if !row.text.isEmpty {
                    MarkdownRendererView(
                        markdown: row.text, theme: theme, contentWidth: width, isStreaming: row.streaming && !cached,
                        linkContext: address.chatLinkContext, mediaReady: mediaReady,
                        onLoadImageData: { try await workspace.imageData($0, in: address) },
                        onPreviewImage: { image, blockID in
                            preview(image, selected: .markdown(blockID), files: row.attachments ?? [], markdown: row.text)
                        }, onOpenFullscreenTable: { sheet = .table($0) }, onOpenURL: openLink,
                        onSaveFile: { openResource($0, saveOnly: true) }, onPairForFiles: fileAccessDenied ? pairAgain : nil,
                        imageNamespace: address.connectionId
                    )
                    .equatable()
                    .environment(\.openURL, OpenURLAction { url in openLink(url); return .handled })
                }
                if showActions {
                    MessageActions(text: row.text, timestamp: row.timestamp, theme: theme,
                                   select: { sheet = .select($0) }, share: { sheet = .share(row.text) })
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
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
        if !files.isEmpty { attachments(files, alignment: .trailing, width: width) }
        if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            UserMessageBubble(text: text, width: width, theme: theme, linkContext: address.chatLinkContext, onOpenURL: openLink)
        }
    }

    @ViewBuilder
    private func attachments(_ files: [QueuedAttachment], alignment: Alignment, width: CGFloat, markdown: String = "") -> some View {
        // 用户图片和气泡共用右边界。多个附件超宽时仍可水平滚动。
        if alignment == .trailing && files.count == 1 {
            attachmentRow(files, markdown: markdown).frame(maxWidth: .infinity, alignment: .trailing)
        } else {
            ScrollView(.horizontal, showsIndicators: false) {
                attachmentRow(files, markdown: markdown).frame(minWidth: width, alignment: alignment)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func attachmentRow(_ files: [QueuedAttachment], markdown: String) -> some View {
        HStack(spacing: 8) {
            ForEach(files) { file in
                if file.isImage {
                    MessageImageThumbnail(workspace: workspace, scope: address, id: file.id, name: file.name,
                                          mimeType: file.mimeType, theme: theme) { image in
                        preview(image, selected: .attachment(file.id), files: files, markdown: markdown)
                    }
                        .id(address.chatLinkContext.cacheScope + file.id + (mediaReady ? "#online" : "#cache"))
                } else {
                    AttachmentLink(workspace: workspace, scope: address, id: file.id, name: file.name, mimeType: file.mimeType)
                }
            }
        }
    }

    private enum SelectedImage {
        case attachment(String)
        case markdown(Int)
    }

    // 按该条消息的显示顺序合并附件与正文图，重复的 Markdown 地址按块 ID 定位。
    private func preview(_ image: UIImage, selected: SelectedImage, files: [QueuedAttachment], markdown: String) {
        var pages: [GalleryImage] = []
        var index: Int?
        for file in files where file.isImage {
            if case .attachment(let id) = selected, id == file.id { index = pages.count }
            pages.append(.attachment(id: file.id, name: file.name, mimeType: file.mimeType, workspace: workspace, scope: address))
        }
        if !markdown.isEmpty {
            let blocks = MarkdownRendererView.blocks(for: markdown, isStreaming: false)
            for case .image(let blockID, _, let raw) in blocks {
                let reference = raw.hasPrefix("//") ? "https:" + raw : raw
                if fileAccessDenied, case .file = try? ChatImageSource(reference) { continue }
                if case .markdown(let id) = selected, id == blockID { index = pages.count }
                pages.append(GalleryImage(reference: reference, cacheScope: address.chatLinkContext.cacheScope,
                                          connection: address.connectionId) { [workspace, address] in
                    try await workspace.imageData(reference, in: address)
                })
            }
        }
        if let index { present(image, pages: pages, index: index) }
    }

    private func present(_ image: UIImage, pages: [GalleryImage], index: Int) {
        guard address == workspace.composer.scope, fileAccessDenied == workspace.fileAccessDenied else { return }
        previewImage = PreviewImagePayload(pages: pages, index: index, image: image)
    }
}

private enum ChatModalSheet: Identifiable {
    case step(ProcessEntry)
    case select(FreeTextSelectionPayload)
    case share(String)
    case table(FullscreenTablePayload)
    case browser(BrowserLaunchRequest)
    case file(LocalPreview)

    var id: String {
        switch self {
        case .step(let entry): return entry.id
        case .select(let text): return text.id.uuidString
        case .share: return "share"
        case .table(let table): return table.id.uuidString
        case .browser(let browser): return browser.id.uuidString
        case .file(let file): return file.url.absoluteString
        }
    }
}

private struct MessageActions: View {
    let text: String
    let timestamp: Date?
    let theme: AppTheme
    let select: (FreeTextSelectionPayload) -> Void
    let share: () -> Void
    @State private var copied = false

    var body: some View {
        HStack(spacing: 15) {
            Spacer()
            if !text.isEmpty {
                Button {
                    Haptic.light()
                    UIPasteboard.general.string = text
                    copied = true
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .foregroundColor(copied ? theme.onlineGreen : theme.textTertiary)
                }
                .accessibilityLabel("复制回复").accessibilityIdentifier("chat.reply.copy")
                .task(id: copied) {
                    guard copied else { return }
                    do { try await Task.sleep(nanoseconds: 1_500_000_000) } catch { return }
                    copied = false
                }
                Button {
                    Haptic.light()
                    select(FreeTextSelectionPayload(text: text, title: "自由选择文字"))
                } label: { Image(systemName: "text.cursor") }
                .accessibilityLabel("自由选择文字").accessibilityIdentifier("chat.reply.select")
                Button(action: share) { Image(systemName: "square.and.arrow.up") }
                    .accessibilityLabel("分享回复")
            }
            if let timestamp {
                Text(ChatMessage(id: "", role: .assistant, timestamp: timestamp).formattedTime)
                    .font(.system(size: 11.5, design: .monospaced))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .accessibilityIdentifier("chat.reply.time")
            }
        }
        .buttonStyle(PressScaleButtonStyle())
        .font(.system(size: 13.5)).foregroundColor(theme.textTertiary)
        .padding(.top, 2)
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

/// 沿用 HermesGo 的已完成行签名与高度估算。流式行不占用静态缓存。
private final class CompletedMessageSignatureCache: ObservableObject {
    struct Entry {
        let item: ReadingItem
        let digest: Int
        let height: CGFloat
        let containsMedia: Bool
    }

    private var entries: [String: Entry] = [:]
    func clear() { entries.removeAll(keepingCapacity: true) }

    func entry(for item: ReadingItem) -> Entry {
        if !item.streaming, let hit = entries[item.id], hit.item == item { return hit }
        var signature = Hasher()
        item.hashContent(into: &signature)
        let files = item.attachments?.isEmpty == false
        let media = files || item.viewedImagePath != nil || item.outputImageItem != nil || item.text.contains("![") || item.text.contains("MEDIA:") || item.text.contains("@image:")
        let lines = max(1, item.text.count / (item.kind == .user ? 20 : 24) + 1)
        let newlines = item.text.utf8.reduce(0) { $1 == 10 ? $0 + 1 : $0 }
        let textHeight = CGFloat(lines) * 23 + CGFloat(newlines) * 12
        let height = max(44, textHeight + (files ? 104 : 0) + (item.kind != .assistant && !item.streaming ? 28 : 0))
        let entry = Entry(item: item, digest: signature.finalize(), height: height, containsMedia: media)
        if !item.streaming {
            if entries.count >= 450 { clear() }
            entries[item.id] = entry
        }
        return entry
    }
}

private extension ReadingItem {
    var timestamp: Date? {
        (completedAt ?? updatedAt ?? startedAt).flatMap(SharedDateFormatters.parseISO8601)
    }

    var isHiddenInChat: Bool {
        if activityType == "checkpoint" { return true }
        if activityType == "reasoning" { return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        return kind == .assistant && text.isEmpty && attachments?.isEmpty != false
    }

    func toolCall(active: Bool) -> ToolCallItem {
        let failed = ["failed", "cancelled", "interrupted"].contains(status ?? "") || (exitCode ?? 0) != 0
        let executing = active && ["running", "in_progress", "pending"].contains(status ?? "")
        let duration = startedAt.flatMap(SharedDateFormatters.parseISO8601).flatMap { start in
            completedAt.flatMap(SharedDateFormatters.parseISO8601).map { max(0, $0.timeIntervalSince(start)) }
        }
        let summary = [text, exitCode.map { "退出码 \($0)" }].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
        return ToolCallItem(id: id, name: activityType == "dynamic_tool" ? text : activityType ?? activityName,
                            argsSummary: text.isEmpty ? activityName : text, rawArgs: "",
                            status: failed ? .failed : (executing ? .running : .completed),
                            durationSeconds: duration, summary: summary)
    }

    var isProcessStep: Bool {
        guard kind == .activity else { return false }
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
        signature.combine(runIssue)
        signature.combine(decision)
        signature.combine(activityType)
        signature.combine(exitCode)
        signature.combine(runId)
        signature.combine(startedAt)
        signature.combine(completedAt)
        signature.combine(updatedAt)
        signature.combine(viewedImagePath)
        signature.combine(outputImageItem)
        signature.combine(outputImageCount)
        for item in attachments ?? [] {
            signature.combine(item.id)
            signature.combine(item.name)
            signature.combine(item.type)
            signature.combine(item.mimeType)
            signature.combine(item.sizeBytes)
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
        case "error": return "执行错误"
        default: return activityType ?? "工具步骤"
        }
    }
}
