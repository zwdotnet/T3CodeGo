import AgentAppCore
import SwiftUI
import T3ClientCore

private extension PreviewConversation {
    var title: LocalizedStringKey {
        self == .standard ? "preview.title" : "preview.long"
    }
}

@MainActor
struct RootContainerView: View {
    let storageCheck: StorageCheck
    @ObservedObject var store: WorkspaceStore
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    // 根视图只保留对象，逐帧的发布由 DrawerOffsetContainer 订阅。
    @State private var drag = DrawerDragController()
    @State private var drawerOpen = false
    @State private var panel: Panel?
    @State private var removing: ConnectionProfile?
    @State private var preview: PreviewConversation?

    private enum Panel: String, Identifiable {
        case storage, outbox, add, pairAgain, requests, queue
        var id: String { rawValue }
    }

    private var theme: AppTheme { AppTheme(isDark: colorScheme == .dark) }

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let split = UIDevice.current.userInterfaceIdiom == .pad && horizontalSizeClass == .regular && width >= 768
            let drawerWidth = min(width * 0.82, 336)
            Group {
                if split {
                    HStack(spacing: 0) {
                        sidebar.frame(width: min(320, max(280, width * 0.28)))
                        Divider().ignoresSafeArea()
                        detail(openDrawer: nil)
                    }
                } else {
                    DrawerOffsetContainer(width: drawerWidth, isOpen: drawerOpen, theme: theme,
                                          drag: drag, close: { finishDrag(open: false) }) {
                        sidebar
                    } main: {
                        detail(openDrawer: { finishDrag(open: true) })
                    }
                    .background(
                        WindowDrawerPanInstaller(
                            isOpen: drawerOpen,
                            isEnabled: panel == nil && removing == nil,
                            drawerWidth: drawerWidth,
                            onPanBegan: { drag.isDragging = true },
                            onPanChanged: { translation in
                                var transaction = Transaction()
                                transaction.disablesAnimations = true
                                withTransaction(transaction) { drag.dragTranslation = translation }
                            },
                            onPanEnded: { finishDrag(open: $0) }
                        )
                        .frame(width: 0, height: 0)
                    )
                }
            }
            .onChange(of: split) { active in
                if active {
                    drawerOpen = false
                    drag.dragTranslation = 0
                    drag.isDragging = false
                }
            }
        }
        .background(theme.background.ignoresSafeArea())
        .sheet(item: $panel) { choice in
            switch choice {
            case .storage: StorageCheckView(check: storageCheck)
            case .outbox: LocalOutboxView(composer: store.composer, directory: store.directory, workspace: store.workspace)
            case .requests, .queue:
                InteractionPanel(store: store.interactions, showsQueue: choice == .queue)
            case .add, .pairAgain:
                PairingView(store: store, replacing: choice == .pairAgain ? store.active : nil) {
                    preview = nil
                }
            }
        }
        .alert(item: $removing) { profile in
            Alert(title: Text("移除「\(profile.label)」？"),
                  message: Text("将删除本机授权、缓存和阅读位置。原草稿和待核对消息保留在“本机发件箱”，仅供查阅。电脑端可在 Sharing & access 撤销授权。"),
                  primaryButton: .destructive(Text("移除")) { Task { await store.remove(profile.id) } },
                  secondaryButton: .cancel(Text("取消")))
        }
        .onChange(of: scenePhase) { phase in
            if phase == .background { store.suspend() }
            if phase == .active { store.resume() }
        }
    }

    private func finishDrag(open: Bool) {
        if drawerOpen != open { Haptic.light() }
        withAnimation(MotionCurves.drawer) {
            drawerOpen = open
            drag.dragTranslation = 0
            drag.isDragging = false
        }
    }

    private var sidebar: some View {
        GeometryReader { proxy in
            ScrollView(.vertical, showsIndicators: false) {
                sidebarContent
                    .frame(maxWidth: .infinity, minHeight: proxy.size.height, alignment: .topLeading)
            }
        }
        .background(theme.sidebarBackground.ignoresSafeArea())
    }

    private var sidebarContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(AgentAppIdentity.current.appName)
                .font(.title2.bold())
                .foregroundColor(theme.textPrimary)
                .padding(.horizontal, 12)
            WorkspaceSidebar(store: store, theme: theme, add: { panel = .add },
                             pairAgain: { panel = .pairAgain }, remove: { removing = store.active }) { thread in
                preview = nil
                store.open(thread)
                if drawerOpen { finishDrag(open: false) }
            }
            Divider().padding(.vertical, 4)
            ForEach(store.active == nil ? PreviewConversation.allCases : [], id: \.self) { conversation in
                Button {
                    preview = conversation
                    if drawerOpen { finishDrag(open: false) }
                } label: {
                    HStack {
                        Label(conversation.title, systemImage: "bubble.left.and.bubble.right")
                        Spacer()
                        if conversation == .long {
                            Text("220 条").font(.caption).foregroundColor(theme.textSecondary)
                        }
                    }
                    .padding(12)
                    .background(preview == conversation ? theme.selectedRow : Color.clear)
                    .cornerRadius(12)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("sidebar.\(conversation.rawValue)")
            }
            Spacer(minLength: 0)
            Button { panel = .outbox } label: {
                Label("本机发件箱", systemImage: "tray").frame(minHeight: 44)
            }
            .padding(.horizontal, 12).accessibilityIdentifier("sidebar.outbox")
            Button { panel = .storage } label: {
                Label("storage.title", systemImage: "internaldrive")
                    .frame(minHeight: 44)
            }
            .padding(.horizontal, 12)
            .accessibilityIdentifier("sidebar.storage")
            Text("\(AppVersion.fullDisplayString) · T3 v\(OrchestrationV2.version)")
                .font(.footnote)
                .foregroundColor(theme.textSecondary)
                .padding(.horizontal, 12)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 18)
    }

    @ViewBuilder
    private func detail(openDrawer: (() -> Void)?) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                if let openDrawer {
                    Button(action: openDrawer) {
                        Image(systemName: "sidebar.left").frame(width: 44, height: 44)
                    }
                    .accessibilityLabel(Text("sidebar.open"))
                    .accessibilityIdentifier("navigation.drawer")
                }
                Group {
                    if let preview { Text(preview.title) }
                    else { Text(store.thread?.title ?? store.project?.title ?? store.active?.label ?? "T3CodeGo") }
                }
                    .font(.headline)
                    .foregroundColor(theme.textPrimary)
                    .lineLimit(1)
                    .padding(.leading, openDrawer == nil ? 10 : 0)
                    .accessibilityIdentifier("navigation.title")
                Spacer()
                if preview != nil {
                    Button("preview.exit") { preview = nil }
                        .frame(minHeight: 44)
                        .padding(.horizontal, 8)
                        .accessibilityIdentifier("preview.exit")
                } else if store.active != nil {
                    if store.loading { ProgressView().padding(.horizontal, 12) }
                    else {
                        Button(action: store.refresh) {
                            Image(systemName: "arrow.clockwise").frame(width: 44, height: 44)
                        }
                        .accessibilityLabel("刷新").accessibilityIdentifier("workspace.refresh")
                    }
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            Divider()
            if let preview {
                ChatPreviewView(conversation: preview, theme: theme)
                    .id(preview)
            } else if let host = store.active {
                workspaceDetail(host, openDrawer: openDrawer)
            } else {
                VStack(spacing: 18) {
                    Image(systemName: "laptopcomputer")
                        .font(.system(size: 48, weight: .medium))
                        .foregroundColor(.accentColor)
                        .accessibilityHidden(true)
                    Text("connection.empty")
                        .font(.title2.bold())
                        .foregroundColor(theme.textPrimary)
                    if let issue = store.issue {
                        Text(issue.localizedDescription).font(.footnote).foregroundColor(.red)
                        Button("重试") { Task { await store.restore() } }
                    }
                    Button("添加电脑") { panel = .add }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .disabled(store.changingConnection)
                        .accessibilityIdentifier("home.pair")
                    Button("preview.open") { preview = .standard }
                        .accessibilityIdentifier("home.preview")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.background.ignoresSafeArea())
    }

    @ViewBuilder
    private func workspaceDetail(_ host: ConnectionProfile, openDrawer: (() -> Void)?) -> some View {
        if let project = store.project {
            HStack {
                Label(store.thread?.worktreePath ?? project.workspaceRoot, systemImage: "folder")
                    .truncationMode(.middle).accessibilityIdentifier("thread.workspace")
                Spacer(minLength: 4)
                if let selection = store.thread?.modelSelection {
                    Text(selection.model).accessibilityIdentifier("thread.model")
                }
            }
            .font(.caption).foregroundColor(theme.textSecondary).lineLimit(1)
            .padding(.horizontal, 18).padding(.vertical, 8)
        }
        if store.offline || store.issue != nil || store.saveFailed {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    if store.offline {
                        Label(store.livePhase == .reconnecting ? "连接中断 · 正在重连" : "离线 · 仅显示本机缓存",
                              systemImage: "wifi.slash")
                    }
                    if let issue = store.issue { Text(issue.localizedDescription) }
                    if store.saveFailed { Text("新内容未能写入缓存，请检查本机存储。") }
                }
                .font(.footnote)
                Spacer()
                Button("重试", action: store.refresh).disabled(store.loading)
            }
            .padding(.horizontal, 18).padding(.vertical, 10)
            .background(Color.orange.opacity(0.12))
        }
        if let window = store.window {
            ThreadReaderView(
                connection: host.id, window: window, theme: theme, cached: store.cachedWindow,
                canLoadHistory: store.canLoadHistory, loadingHistory: store.loadingHistory, historyIssue: store.historyIssue,
                onEarlier: { automatic in
                    store.loadEarlier(windowID: window.windowID, cursor: window.historyCursor, automatic: automatic)
                },
                onPosition: { position in
                    store.updatePosition(position, connection: host.id, windowID: window.windowID)
                }
            )
            .id(window.windowID)
            let address = DeliveryScope(profile: host, threadId: window.threadId)
            InteractionBar(store: store.interactions, openRequests: { panel = .requests }, openQueue: { panel = .queue })
            ConversationComposer(store: store.composer, address: address, readOnly: host.requestedAccess == .readOnly,
                                 runMessage: window.runUserMessageId, theme: theme)
                .id(address)
                .disabled(store.changingConnection)
        } else {
            VStack(spacing: 16) {
                if store.loading || store.changingConnection {
                    ProgressView(store.thread == nil ? "正在读取项目…" : "正在读取线程…")
                } else if store.workspace == nil && store.issue != nil && !store.offline {
                    Button("重新配对") { panel = .pairAgain }.buttonStyle(.bordered)
                } else if store.offline && (store.thread != nil || store.workspace == nil) {
                    Text("本机还没有此内容的缓存")
                } else if store.workspace?.snapshot.projects.isEmpty == true {
                    Text("这台电脑还没有项目")
                } else if let openDrawer {
                    Button(action: openDrawer) { Label("选择项目和线程", systemImage: "sidebar.left") }
                        .buttonStyle(.bordered)
                } else {
                    Text("请从左侧选择线程")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// 仅这个容器观察逐帧拖动。侧栏固定在 x=0，主画布和遮罩一起移动。
private struct DrawerOffsetContainer<Sidebar: View, Main: View>: View {
    let width: CGFloat
    let isOpen: Bool
    let theme: AppTheme
    @ObservedObject var drag: DrawerDragController
    let close: () -> Void
    @ViewBuilder let sidebar: () -> Sidebar
    @ViewBuilder let main: () -> Main

    var body: some View {
        let offset = min(width, max(0, (isOpen ? width : 0) + drag.dragTranslation))
        let progress = offset / max(1, width)
        ZStack(alignment: .leading) {
            theme.sidebarBackground.ignoresSafeArea()
            sidebar()
                .frame(width: width)
                .opacity(0.35 + 0.65 * progress)
            main()
                .overlay(
                    Color.black.opacity(0.45 * progress)
                        .ignoresSafeArea()
                        .allowsHitTesting(isOpen)
                        .onTapGesture(perform: close)
                )
                .offset(x: offset)
                .shadow(color: Color.black.opacity(0.35 * progress), radius: 18, x: -4)
        }
        .animation(drag.isDragging ? nil : MotionCurves.drawer, value: isOpen)
    }
}
