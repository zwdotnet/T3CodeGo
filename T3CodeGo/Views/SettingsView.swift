import AgentAppCore
import SwiftUI
import T3ClientCore

struct AppearancePreferences: DynamicProperty {
    @AppStorage("appearance.scheme") var scheme = AppColorSchemePreference.system
    @AppStorage("appearance.scale") var scale = FontScaleLevel.standard
    @AppStorage("appearance.font") var font = AppFontStyle.system
    @AppStorage("appearance.oled") var oled = true
    @Environment(\.colorScheme) private var system

    var theme: AppTheme {
        AppTheme(isDark: (scheme.colorScheme ?? system) == .dark,
                 typography: TypographySettings(scaleLevel: scale, fontStyle: font, oledDarkWeightStepDown: oled))
    }
}

struct AppMark: View {
    let size: CGFloat
    var body: some View {
        Image("AppMark").resizable().scaledToFit().frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: size * 0.225, style: .continuous))
            .accessibilityHidden(true)
    }
}

@MainActor
struct SettingsView: View {
    @ObservedObject var store: WorkspaceStore
    let check: StorageCheck
    @ObservedObject var notifications = WorkspaceNotifications.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @State private var panel: Panel?
    @State private var removing: ConnectionProfile?
    var appearance = AppearancePreferences()
    private var theme: AppTheme { appearance.theme }

    private enum Panel: String, Identifiable {
        case storage, records, add, replace
        var id: String { rawValue }
    }

    var body: some View {
        NavigationView {
            Form {
                Section(header: Text("设备")) {
                    NavigationLink(destination: devices) {
                        row("电脑管理", "已保存 \(store.directory.profiles.count) 台 · 添加、切换与配对", icon: "server.rack")
                    }
                    .accessibilityIdentifier("settings.devices")
                }
                Section(header: Text("通知")) {
                    Toggle(isOn: Binding(get: { notifications.enabled }, set: { value in
                        Task { await notifications.setEnabled(value) }
                    })) {
                        row("后台通知与快捷审批", "切到后台后短时间内提醒任务完成和待处理请求。快捷审批需解锁。", icon: "bell.badge")
                    }
                    .accessibilityIdentifier("settings.notifications")
                    .disabled(notifications.requesting)
                    if notifications.denied {
                        Button("在系统设置中允许通知") {
                            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                        }
                        .accessibilityIdentifier("settings.notifications.system")
                    }
                }
                .task(id: scenePhase) {
                    if scenePhase == .active { await notifications.checkPermission() }
                }
                Section(header: Text("外观与排版")) {
                    Picker(selection: appearance.$scheme) {
                        ForEach(AppColorSchemePreference.allCases) { item in Text(item.displayName).tag(item) }
                    } label: { row("主题模式", "", icon: "paintbrush") }
                    .pickerStyle(.menu).accessibilityIdentifier("settings.theme")
                    VStack(alignment: .leading, spacing: 12) {
                        row("对话字号", String(format: "正文 %.1f pt", Double(theme.scaled(16))), icon: "textformat.size")
                        Picker("对话字号", selection: appearance.$scale) {
                            ForEach(FontScaleLevel.allCases) { item in Text(item.displayName).tag(item) }
                        }
                        .pickerStyle(.segmented).accessibilityIdentifier("settings.scale")
                        VStack(alignment: .leading, spacing: 6) {
                            Text("排版预览 · T3CodeGo").font(theme.font(16, weight: .medium))
                            Text("在手机上继续电脑上的对话。").font(theme.font(16))
                            Text("let count = messages.count").font(theme.font(14, monospaced: true))
                                .foregroundColor(theme.textSecondary)
                        }
                        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 12).fill(theme.sunken))
                    }
                    .padding(.vertical, 6)
                    Picker(selection: appearance.$font) {
                        ForEach(AppFontStyle.allCases) { item in Text(item.displayName).tag(item) }
                    } label: { row("正文字体", "代码块使用等宽字体", icon: "textformat") }
                    .pickerStyle(.menu)
                    Toggle(isOn: appearance.$oled) { row("OLED 暗色字重降档", "深色下减轻一档笔画", icon: "moon.stars") }
                }
                Section(header: Text("本机数据")) {
                    Button { panel = .records } label: {
                        row("草稿与待核对消息", "查看未发送的内容和待确认记录", icon: "tray")
                    }
                    .accessibilityIdentifier("settings.outbox")
                    NavigationLink(destination: about) {
                        row("关于与诊断", AppVersion.fullDisplayString, icon: "info.circle")
                    }
                    .accessibilityIdentifier("settings.about")
                }
            }
            .navigationTitle("设置").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }.accessibilityIdentifier("settings.done")
                }
            }
        }
        .navigationViewStyle(.stack)
        .preferredColorScheme(appearance.scheme.colorScheme)
        .sheet(item: $panel) { choice in
            switch choice {
            case .storage: StorageCheckView(check: check)
            case .records: LocalOutboxView(composer: store.composer, directory: store.directory, workspace: store.workspace)
            case .add, .replace: PairingView(store: store, replacing: choice == .replace ? store.active : nil) {}
            }
        }
        .alert(item: $removing) { profile in removalAlert(profile, store: store) }
    }

    private var devices: some View {
        Form {
            Section {
                ForEach(store.directory.profiles) { item in
                    Button { Task { await store.select(item.id) } } label: {
                        HStack {
                            row(item.label, item.baseURL.absoluteString, icon: "desktopcomputer")
                            if store.active?.id == item.id { Image(systemName: "checkmark") }
                        }
                    }
                }
                Button { panel = .add } label: { Label("连接电脑", systemImage: "plus") }
            }
            if let active = store.active {
                Section(header: Text(active.label)) {
                    Text(active.serverVersion)
                    Text(store.access.map { $0.canOperate ? "会话 · 可操作" : "会话 · 只读" } ?? "等待连接")
                    if let access = store.access {
                        Label(access.canReadFiles ? "可读取电脑文件和图片" : "需重新配对才能读取电脑文件和图片",
                              systemImage: access.canReadFiles ? "doc" : "lock")
                            .font(.footnote).foregroundColor(.secondary)
                        Label(access.canWriteGit ? "可切换分支和管理工作树" : "Git 只读 · 写入需配对时选“操作与 Git”",
                              systemImage: access.canWriteGit ? "arrow.triangle.branch" : "lock")
                            .font(.footnote).foregroundColor(.secondary)
                        Label(access.canOperateTerminal ? "终端 · 可交互" : (access.canReadTerminal ? "终端 · 只读" : "终端 · 未授权"),
                              systemImage: "terminal")
                            .font(.footnote).foregroundColor(.secondary)
                        Label(access.canOperatePreview ? "网页预览 · 可新建" : "网页预览 · 只读电脑标签", systemImage: "globe")
                            .font(.footnote).foregroundColor(.secondary)
                    }
                    Button("重新配对") { panel = .replace }
                    Button("移除这台电脑", role: .destructive) { removing = active }
                }
            }
        }
        .disabled(store.changingConnection).navigationTitle("电脑管理")
    }

    private var about: some View {
        Form {
            Section {
                HStack(spacing: 14) {
                    AppMark(size: 52)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("T3CodeGo").font(.headline)
                        Text(AppVersion.fullDisplayString).foregroundColor(.secondary)
                            .accessibilityIdentifier("about.version")
                    }
                }.padding(.vertical, 6)
                Text("T3 编排协议 v\(OrchestrationV2.version)")
            }
            Section(header: Text("诊断")) {
                Button { panel = .storage } label: {
                    row("存储自检", "用独立记录检查重启后的本机存储", icon: "internaldrive")
                }.accessibilityIdentifier("settings.storage")
            }
        }.navigationTitle("关于与诊断")
    }

    private func row(_ title: String, _ subtitle: String, icon: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon).foregroundColor(theme.accent).frame(width: 38, height: 38)
                .background(RoundedRectangle(cornerRadius: 10).fill(theme.surfaceElevated))
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.body.weight(.medium)).foregroundColor(.primary)
                if !subtitle.isEmpty { Text(subtitle).font(.footnote).foregroundColor(.secondary) }
            }
        }.padding(.vertical, 5)
    }
}

@MainActor
func removalAlert(_ profile: ConnectionProfile, store: WorkspaceStore) -> Alert {
    Alert(title: Text("移除「\(profile.label)」？"),
          message: Text("将删除本机授权、缓存和阅读位置。原消息保留在“设置 → 草稿与待核对消息”，仅供查阅。电脑端可在 Sharing & access 撤销授权。"),
          primaryButton: .destructive(Text("移除")) { Task { await store.remove(profile.id) } },
          secondaryButton: .cancel(Text("取消")))
}
