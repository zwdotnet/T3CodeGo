import AgentAppCore
import SwiftUI
import T3ClientCore
import UIKit

@MainActor
struct WebPreviewView: View {
    @ObservedObject var workspace: WorkspaceStore
    let theme: AppTheme
    @Environment(\.dismiss) private var dismiss
    @State private var scope: DeliveryScope?
    @State private var tabs: [PreviewTab] = []
    @State private var server = true
    @State private var secure = false
    @State private var port = "3000"
    @State private var path = "/"
    @State private var error: T3Error?
    @State private var loading = false
    @State private var verified = false
    @State private var action: Task<Void, Never>?
    @State private var page: Page?
    @State private var retry = 0

    private struct Page: Identifiable {
        let id = UUID()
        let target: ReviewTarget
        let site: PreviewSite?
        let tab: PreviewTab?
        var origin: String { site?.origin ?? tab?.origin ?? "" }
    }

    private var selection: ToolSelection {
        ToolSelection(target: workspace.reviewTarget, access: workspace.access, retry: retry)
    }

    var body: some View {
        NavigationView {
            Group {
                if let page, selection.target == page.target, verified {
                    PreviewContent(workspace: workspace, target: page.target, origin: page.origin,
                                   site: page.site, tab: page.tab) { if self.page?.id == page.id { leave($0) } }
                        .id(page.id)
                } else { launcher }
            }
            .navigationTitle("网页预览").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if page != nil {
                        Button("返回") { leave(nil) }.accessibilityIdentifier("preview.back")
                    } else {
                        Button("完成") { dismiss() }.accessibilityIdentifier("preview.done")
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    if page != nil {
                        Button("完成") { dismiss() }.accessibilityIdentifier("preview.done")
                    } else {
                        Button { retry += 1 } label: { Image(systemName: "arrow.clockwise") }
                            .disabled(loading).accessibilityLabel("刷新网页预览").accessibilityIdentifier("preview.refresh")
                    }
                }
            }
        }
        .navigationViewStyle(.stack).tint(theme.accent)
        .task(id: selection) { await prepare(selection) }
        .onDisappear { action?.cancel(); page = nil }
    }

    private var launcher: some View {
        Form {
            if let error {
                Section { Label(error.localizedDescription, systemImage: "exclamationmark.circle")
                        .foregroundColor(theme.dangerRed).accessibilityIdentifier("preview.issue") }
            }
            if loading { ProgressView("正在核对电脑…") }
            Section(header: Text("当前会话的电脑预览")) {
                if tabs.isEmpty {
                    Text(workspace.access?.serverBrowser == true ? "暂无可查看的本地标签" : "电脑未启用浏览器预览")
                        .foregroundColor(.secondary)
                }
                ForEach(Array(tabs.enumerated()), id: \.element.id) { index, tab in
                    Button {
                        if let target = selection.target { page = Page(target: target, site: nil, tab: tab) }
                    } label: {
                        HStack {
                            Label(tab.origin, systemImage: "desktopcomputer").lineLimit(1)
                            Spacer()
                            if tab.failed { Text("载入失败").font(.footnote) }
                            Image(systemName: "chevron.right").font(.caption)
                        }
                    }.accessibilityIdentifier("preview.tab.\(index)")
                }
            }.disabled(!verified || loading)
            Section(header: Text("打开开发服务"), footer: Text(hint)) {
                Picker("打开方式", selection: $server) {
                    Text("电脑浏览器").tag(true)
                    Text("手机直连").tag(false)
                }.pickerStyle(.segmented).accessibilityIdentifier("preview.mode")
                HStack {
                    Text(server ? "localhost" : workspace.active?.baseURL.host ?? "当前电脑").lineLimit(1)
                    Spacer()
                    TextField("端口", text: $port).multilineTextAlignment(.trailing).keyboardType(.numberPad)
                        .frame(width: 88).accessibilityIdentifier("preview.port")
                }
                HStack {
                    Text("路径")
                    TextField("/", text: $path).multilineTextAlignment(.trailing).textInputAutocapitalization(.never)
                        .disableAutocorrection(true).keyboardType(.URL).privacySensitive().accessibilityIdentifier("preview.path")
                }
                Toggle("HTTPS", isOn: $secure)
                Button { open() } label: {
                    Label(server ? "在电脑上新建预览" : "在手机上打开", systemImage: "globe")
                }
                .disabled(server && (workspace.access?.canOperatePreview != true || workspace.access?.serverBrowser != true))
                .accessibilityIdentifier("preview.open")
            }.disabled(!verified || loading)
        }
    }

    private var hint: String {
        if !server { return "开发服务需允许手机访问。使用临时网页数据，仅可浏览同一来源。" }
        if workspace.access?.serverBrowser != true { return T3Error.previewUnavailable.localizedDescription }
        if workspace.access?.canOperatePreview != true { return T3Error.previewDenied.localizedDescription }
        return "电脑访问本机端口，手机只接收画面。退出后标签保留在电脑上。"
    }

    private func leave(_ issue: T3Error?) {
        page = nil
        error = issue
    }

    private func prepare(_ context: ToolSelection) async {
        action?.cancel()
        action = nil
        page = nil
        tabs = []
        verified = false
        loading = false
        error = nil
        guard let target = context.target else { error = workspace.issue ?? .network; return }
        if let scope, scope != target.scope { error = .threadMismatch; return }
        scope = target.scope
        #if DEBUG && targetEnvironment(simulator)
        if SimulatorCapture.requested == .tools {
            verified = true
            tabs = DeveloperSample.tabs(target)
            return
        }
        #endif
        do {
            let live = try workspace.toolConnection(target)
            loading = true
            if context.access?.serverBrowser == true {
                do {
                    let list = try await live.previewTabs(target)
                    guard !Task.isCancelled, context == selection else { return }
                    tabs = list
                } catch let issue as T3Error where [.previewUnavailable, .invalidResponse, .commandRejected].contains(issue) {
                    try await live.verifyTools(target)
                    guard !Task.isCancelled, context == selection else { return }
                    server = false
                    error = .previewUnavailable
                }
            } else {
                try await live.verifyTools(target)
                guard !Task.isCancelled, context == selection else { return }
                server = false
            }
            loading = false
            verified = true
            while true {
                try await Task.sleep(nanoseconds: 15_000_000_000)
                try await live.verifyTools(target)
            }
        } catch let failure where !Task.isCancelled && context == selection {
            loading = false
            verified = false
            tabs = []
            leave(failure as? T3Error ?? .network)
        } catch {}
    }

    private func open() {
        guard verified, !loading, let target = selection.target, let profile = workspace.active else { return }
        error = nil
        loading = true
        let context = selection
        action = Task {
            defer { if !Task.isCancelled && context == selection { loading = false } }
            do {
                let site = try PreviewSite(profile: profile, server: server, secure: secure, port: port, path: path)
                #if DEBUG && targetEnvironment(simulator)
                if SimulatorCapture.requested == .tools {
                    page = Page(target: target, site: server ? nil : site, tab: server ? tabs.first : nil)
                    return
                }
                #endif
                let live = try workspace.toolConnection(target)
                if server {
                    let tab = try await live.openPreview(target, site: site)
                    guard !Task.isCancelled, verified, context == selection else { return }
                    tabs.append(tab)
                    page = Page(target: target, site: nil, tab: tab)
                } else {
                    try await live.verifyTools(target)
                    guard !Task.isCancelled, verified, context == selection else { return }
                    page = Page(target: target, site: site, tab: nil)
                }
            } catch let problem where !Task.isCancelled && context == selection { error = problem as? T3Error ?? .previewLoad }
            catch {}
        }
    }
}

@MainActor
private struct PreviewContent: View {
    @ObservedObject var workspace: WorkspaceStore
    let target: ReviewTarget
    let origin: String
    let site: PreviewSite?
    let tab: PreviewTab?
    let leave: (T3Error?) -> Void
    @State private var frame: UIImage?
    @State private var loading = true
    @State private var active = true

    var body: some View {
        VStack(spacing: 0) {
            Label(origin, systemImage: site == nil ? "desktopcomputer" : "iphone")
                .font(.footnote.monospaced()).lineLimit(1).padding(10).accessibilityIdentifier("preview.origin")
            Divider()
            ZStack {
                if let site {
                    IsolatedWebPage(site: site) { issue in
                        guard active else { return }
                        if let issue { leave(issue) } else { loading = false }
                    }
                } else if let frame {
                    Image(uiImage: frame).resizable().scaledToFit().accessibilityLabel("电脑预览画面")
                        .accessibilityIdentifier("preview.image")
                }
                if loading { ProgressView("正在载入网页…") }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .privacySensitive()
        .onDisappear { active = false; frame = nil }
        .task {
            do { try await Task.sleep(nanoseconds: 55_000_000_000) } catch { return }
            if active && loading { leave(site == nil ? .previewUnavailable : .previewLoad) }
        }
        .task {
            guard let tab else { return }
            #if DEBUG && targetEnvironment(simulator)
            if SimulatorCapture.requested == .tools {
                frame = DeveloperSample.frame()
                loading = false
                return
            }
            #endif
            do {
                try await workspace.toolConnection(target).watchPreview(tab) { data in
                    guard active, workspace.reviewTarget == target, let image = UIImage(data: data),
                          image.size.width <= 4096, image.size.height <= 4096 else { return false }
                    frame = image
                    loading = false
                    return true
                }
            } catch let problem where !Task.isCancelled && active {
                frame = nil
                leave(problem as? T3Error ?? .previewLoad)
            } catch {}
        }
    }
}
