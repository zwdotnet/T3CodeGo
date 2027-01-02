import AgentAppCore
import SwiftUI
import T3ClientCore

@MainActor
struct RootContainerView: View {
    let storageCheck: StorageCheck
    @ObservedObject var store: WorkspaceStore
    @ObservedObject var notifications = WorkspaceNotifications.shared
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var folders = SidebarState()
    @State private var drag = DrawerDragController()
    @State private var drawerOpen = false
    @State private var pending: Destination?
    @State private var panel: Panel?
    @State private var removing: ConnectionProfile?
    @State private var preview: PreviewConversation?
    @State private var creationProject: ProjectID?
    @State private var notificationUnavailable = false
    var appearance = AppearancePreferences()
    private var theme: AppTheme { appearance.theme }

    private enum Panel: String, Identifiable {
        case settings, add, pairAgain, requests, queue, details, create, review, terminal, webPreview
        var id: String { rawValue }
    }

    private enum Destination {
        case thread(UUID, ThreadListing)
        case create(UUID, ProjectID)
        case preview(PreviewConversation)
    }

    private var previewEnabled: Bool {
        #if DEBUG && targetEnvironment(simulator)
        return ProcessInfo.processInfo.arguments.contains("--preview-tests") && store.active == nil
        #else
        return false
        #endif
    }

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let split = UIDevice.current.userInterfaceIdiom == .pad && horizontalSizeClass == .regular && width >= 768
            Group {
                if split {
                    HStack(spacing: 0) {
                        sidebar.frame(width: min(320, max(280, width * 0.28)))
                        Divider().ignoresSafeArea()
                        detail(split: true)
                    }
                } else {
                    compact(width: width)
                }
            }
            .onChange(of: split) { _ in
                finishDrag(open: false)
                applySelection()
            }
        }
        .background(theme.background.ignoresSafeArea())
        .preferredColorScheme(appearance.scheme.colorScheme)
        .sheet(item: $panel) { choice in
            switch choice {
            case .settings: SettingsView(store: store, check: storageCheck)
            case .details: ThreadInfoView(store: store)
            case .review: CodeReviewView(workspace: store, theme: theme)
            case .terminal: TerminalView(workspace: store, theme: theme)
            case .webPreview: WebPreviewView(workspace: store, theme: theme)
            case .requests, .queue:
                InteractionPanel(store: store.interactions, showsQueue: choice == .queue, workspace: store)
            case .add, .pairAgain:
                PairingView(store: store, replacing: choice == .pairAgain ? store.active : nil) {
                    preview = nil
                    finishDrag(open: false)
                }
            case .create:
                if let creationProject, let active = store.active {
                    NewThreadView(workspace: store, profile: active, projectID: creationProject, theme: theme)
                }
            }
        }
        .alert(item: $removing) { profile in removalAlert(profile, store: store) }
        .alert("无法核对通知对应的会话", isPresented: $notificationUnavailable) {
            Button("好", role: .cancel) {}
        } message: {
            Text("请确认当前电脑和连接状态，再从会话中查看最新请求。")
        }
        .onAppear { openNotificationIfReady() }
        .onChange(of: readyNotification) { _ in openNotificationIfReady() }
        .onChange(of: store.active?.id) { _ in
            pending = nil
            preview = nil
        }
        .onChange(of: scenePhase) { phase in
            if phase == .background { store.suspend() }
            if phase == .active { store.resume() }
        }
    }

    private var readyNotification: UUID? {
        guard scenePhase == .active, store.restored, !store.suspended, !store.changingConnection,
              store.livePhase == .synchronized || store.active == nil || store.offline || store.issue != nil else { return nil }
        return notifications.destination?.id
    }

    private func openNotificationIfReady() {
        guard readyNotification != nil, let destination = notifications.takeDestination() else { return }
        pending = nil
        removing = nil
        preview = nil
        finishDrag(open: false)
        guard store.openNotification(destination) else {
            panel = nil
            notificationUnavailable = true
            return
        }
        panel = destination.decision != nil || store.thread?.pendingRuntimeRequest != nil ? .requests : nil
    }

    private func compact(width: CGFloat) -> some View {
        let drawerWidth = min(width * 0.82, 336)
        return ZStack(alignment: .leading) {
            sidebar.frame(width: drawerWidth)
            DrawerCanvas(width: drawerWidth, isOpen: drawerOpen, reduceMotion: reduceMotion, drag: drag,
                         close: { finishDrag(open: false) }, closed: applySelection) {
                detail(split: false).frame(width: width)
            }
        }
        .background(
            WindowDrawerPanInstaller(
                isOpen: drawerOpen,
                isEnabled: panel == nil && removing == nil,
                drawerWidth: drawerWidth,
                onPanBegan: {
                    pending = nil
                    drag.isDragging = true
                },
                onPanChanged: { translation in
                    var transaction = Transaction()
                    transaction.disablesAnimations = true
                    withTransaction(transaction) { drag.dragTranslation = translation }
                },
                onPanEnded: { finishDrag(open: $0) }
            ).frame(width: 0, height: 0)
        )
    }

    private func finishDrag(open: Bool) {
        if open { pending = nil }
        if drawerOpen != open { Haptic.light() }
        drawerOpen = open
        drag.dragTranslation = 0
        drag.isDragging = false
    }

    private func choose(_ destination: Destination) {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        if case .thread(let connection, let listing) = destination, connection == store.active?.id {
            store.prepareToOpen(listing)
        }
        pending = destination
        if drawerOpen {
            finishDrag(open: false)
            if reduceMotion { applySelection() }
        } else { applySelection() }
    }

    private func applySelection() {
        guard let destination = pending, !drawerOpen, !drag.isDragging else { return }
        pending = nil
        switch destination {
        case .thread(let connection, let thread):
            guard connection == store.active?.id else { return }
            preview = nil
            if store.window?.threadId != thread.id { store.open(thread) }
        case .create(let connection, let project):
            guard connection == store.active?.id, store.canCreateThread else { return }
            creationProject = project
            panel = .create
        case .preview(let value): if previewEnabled { preview = value }
        }
    }

    private func create(_ project: ProjectID) {
        if let active = store.active { choose(.create(active.id, project)) }
    }

    private var sidebar: some View {
        WorkspaceSidebar(store: store, state: folders, theme: theme,
                         add: { panel = .add }, pairAgain: { panel = .pairAgain }, remove: { removing = store.active },
                         open: { item in if let id = store.active?.id { choose(.thread(id, item)) } },
                         create: create, settings: { panel = .settings },
                         toggleTheme: { appearance.scheme = theme.isDark ? .light : .dark },
                         previewEnabled: previewEnabled, preview: { choose(.preview($0)) })
    }

    private func detail(split: Bool) -> some View {
        VStack(spacing: 0) {
            header(split: split)
            if preview == nil, let parent = store.parentThread {
                Button { store.open(parent) } label: {
                    Label((parent.isSubagent ? "返回上级会话 · " : "返回主会话 · ") + parent.title,
                          systemImage: "arrow.uturn.left")
                        .lineLimit(1).frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .font(.footnote)
                .accessibilityIdentifier("thread.parent")
            }
            if let preview, previewEnabled {
                ChatPreviewView(conversation: preview, theme: theme).id(preview)
            } else if let host = store.active, let window = store.window {
                conversation(host, window: window)
            } else if store.loading && store.thread != nil {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                WorkspaceHome(store: store, theme: theme, split: split,
                              pair: { panel = store.active == nil ? .add : .pairAgain },
                              select: { finishDrag(open: true) }, create: create)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.background.ignoresSafeArea())
        .disabled(pending != nil || store.changingConnection)
    }

    private func header(split: Bool) -> some View {
        ZStack {
            HStack(spacing: 6) {
                if store.loading || ["running", "starting", "preparing"].contains(store.thread?.status ?? "") {
                    ProgressView().scaleEffect(0.7).frame(width: 16, height: 16)
                }
                if let preview {
                    Text(preview == .standard ? "聊天预览" : "长对话预览")
                        .accessibilityIdentifier("navigation.title")
                } else if let thread = store.thread {
                    Text(thread.title.isEmpty ? "未命名会话" : thread.title)
                        .accessibilityIdentifier("navigation.title")
                }
            }
            .font(.system(size: 16, weight: .semibold)).foregroundColor(theme.textPrimary)
            .lineLimit(1).padding(.horizontal, preview == nil ? 50 : 84)
            HStack(spacing: 0) {
                if !split {
                    Button { finishDrag(open: true) } label: {
                        Image(systemName: "line.3.horizontal").frame(width: 44, height: 44)
                    }.accessibilityLabel(Text("sidebar.open")).accessibilityIdentifier("navigation.drawer")
                }
                Spacer()
                if preview != nil {
                    Button("preview.exit") { preview = nil }.accessibilityIdentifier("preview.exit")
                } else if store.active != nil {
                    Menu {
                        if store.thread?.isSubagent == false {
                            Button { panel = .review } label: { Label("代码审阅", systemImage: "chevron.left.forwardslash.chevron.right") }
                                .accessibilityIdentifier("navigation.review")
                            Button { panel = .terminal } label: { Label("终端", systemImage: "terminal") }
                                .accessibilityIdentifier("navigation.terminal")
                            Button { panel = .webPreview } label: { Label("网页预览", systemImage: "globe") }
                                .accessibilityIdentifier("navigation.webPreview")
                        }
                        if store.thread != nil {
                            Button { panel = .details } label: { Label("会话信息", systemImage: "info.circle") }
                        }
                        if let project = store.project, project.archivedAt == nil, store.canCreateThread {
                            Button { create(project.id) } label: { Label("新建对话", systemImage: "square.and.pencil") }
                        }
                        Button(action: store.refresh) { Label("刷新", systemImage: "arrow.clockwise") }
                        Button { panel = .settings } label: { Label("设置", systemImage: "gearshape") }
                    } label: { Image(systemName: "ellipsis").frame(width: 44, height: 44) }
                    .accessibilityLabel("更多").accessibilityIdentifier("navigation.more")
                }
            }
            .foregroundColor(theme.textPrimary).font(.system(size: 18, weight: .medium))
        }
        .frame(height: 48).padding(.horizontal, 8)
    }

    @ViewBuilder
    private func conversation(_ host: ConnectionProfile, window: ReadingWindow) -> some View {
        let address = DeliveryScope(profile: host, threadId: window.threadId)
        let unread = visibleUnreadThread
        if store.offline || store.issue != nil || store.saveFailed {
            HStack(spacing: 8) {
                Image(systemName: store.offline ? "wifi.slash" : "exclamationmark.circle")
                Text(status).lineLimit(2)
                Spacer(minLength: 4)
                Button("重试", action: store.refresh).disabled(store.loading)
            }
            .font(.footnote).padding(.horizontal, 18).padding(.vertical, 6)
            .background(theme.warningAmber.opacity(0.1)).accessibilityIdentifier("thread.status")
        }
        ThreadReaderView(
            connection: host.id, window: window, theme: theme, cached: store.cachedWindow,
            canLoadHistory: store.canLoadHistory, loadingHistory: store.loadingHistory, historyIssue: store.historyIssue,
            onEarlier: { automatic in
                store.loadEarlier(windowID: window.windowID, cursor: window.historyCursor, automatic: automatic)
            },
            onPosition: { position in
                store.updatePosition(position, connection: host.id, windowID: window.windowID)
            },
            workspace: store, address: address, interactions: store.interactions, feedback: store.composer.feedback,
            mediaReady: store.livePhase == .synchronized && !store.offline,
            fileAccessDenied: store.fileAccessDenied, pairAgain: { panel = .pairAgain },
            openQueue: { panel = .queue }
        )
        .task(id: unread) {
            if let unread, !Task.isCancelled { store.markRead(unread, connection: host.id) }
        }
        InteractionBar(store: store.interactions, openRequests: { panel = .requests }, openQueue: { panel = .queue })
        if store.thread?.isProviderNativeSubagent == true {
            Label("子代理会话只读", systemImage: "lock").font(.footnote).foregroundColor(theme.textSecondary)
                .frame(minHeight: 44).accessibilityIdentifier("thread.readOnly")
        } else {
            ConversationComposer(store: store.composer, workspace: store, address: address, theme: theme,
                                 info: { panel = .details }, create: create)
                .id(address)
        }
    }

    // 仅当前台真实窗口可读时确认。抽屉预取、过期缓存或切换途中均不消费提醒。
    private var visibleUnreadThread: ThreadListing? {
        guard scenePhase == .active, panel == nil, pending == nil, !drawerOpen,
              !store.cachedWindow, !store.loading, !store.offline, let thread = store.thread,
              store.window?.threadId == thread.id, case .completed? = store.workspace?.attention(for: thread) else { return nil }
        return thread
    }

    private var status: String {
        if store.saveFailed { return "缓存写入失败，请检查存储空间" }
        if store.offline { return store.livePhase == .reconnecting ? "连接中断 · 正在重连" : "离线 · 仅显示本机缓存" }
        return store.issue?.localizedDescription ?? ""
    }
}

/// 手势只更新外层位移。聊天列表、标题和输入栏构成同一固定宽度画布。
private struct DrawerCanvas<Content: View>: View {
    let width: CGFloat
    let isOpen: Bool
    let reduceMotion: Bool
    @ObservedObject var drag: DrawerDragController
    let close: () -> Void
    let closed: () -> Void
    @ViewBuilder let content: () -> Content

    var body: some View {
        let offset = min(width, max(0, (isOpen ? width : 0) + drag.dragTranslation))
        content()
            .transaction { transaction in transaction.animation = nil }
            .modifier(CanvasMotion(distance: offset, width: width, open: isOpen, close: close, closed: closed))
            .animation(drag.isDragging || reduceMotion ? nil : MotionCurves.drawer, value: offset)
    }
}

private struct CanvasMotion: AnimatableModifier {
    var distance: CGFloat
    let width: CGFloat
    let open: Bool
    let close: () -> Void
    let closed: () -> Void

    var animatableData: CGFloat {
        get { distance }
        set { distance = newValue }
    }

    func body(content: Content) -> some View {
        let progress = min(1, max(0, distance / max(1, width)))
        content
            .overlay(
                Color.black.opacity(0.5 * progress).ignoresSafeArea()
                    .contentShape(Rectangle()).allowsHitTesting(open || distance > 0)
                    .onTapGesture(perform: close)
            )
            .shadow(color: Color.black.opacity(0.3 * progress), radius: 16, x: -4)
            .offset(x: distance)
            .transaction { transaction in transaction.animation = nil }
            .onChange(of: distance) { position in
                if !open && position == 0 { closed() }
            }
    }
}
