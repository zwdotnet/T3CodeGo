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
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    // 根视图只保留对象，逐帧的发布由 DrawerOffsetContainer 订阅。
    @State private var drag = DrawerDragController()
    @State private var drawerOpen = false
    @State private var showingStorage = false
    @State private var preview: PreviewConversation?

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
                            isEnabled: !showingStorage,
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
        .sheet(isPresented: $showingStorage) { StorageCheckView(check: storageCheck) }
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
            Label("connection.empty", systemImage: "desktopcomputer")
                .font(.subheadline)
                .foregroundColor(theme.textSecondary)
                .padding(.horizontal, 12)
            Divider().padding(.vertical, 4)
            ForEach(PreviewConversation.allCases, id: \.self) { conversation in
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
            Button { showingStorage = true } label: {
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
                Text(preview?.title ?? "T3CodeGo")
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
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            Divider()
            if let preview {
                ChatPreviewView(conversation: preview, theme: theme)
                    .id(preview)
            } else {
                VStack(spacing: 18) {
                    Image(systemName: "laptopcomputer")
                        .font(.system(size: 48, weight: .medium))
                        .foregroundColor(.accentColor)
                        .accessibilityHidden(true)
                    Text("connection.empty")
                        .font(.title2.bold())
                        .foregroundColor(theme.textPrimary)
                    Button("preview.open") { preview = .standard }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .accessibilityIdentifier("home.preview")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.background.ignoresSafeArea())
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
