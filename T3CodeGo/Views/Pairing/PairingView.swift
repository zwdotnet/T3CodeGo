import SwiftUI
import T3ClientCore
import UIKit

@MainActor
struct PairingView: View {
    @ObservedObject var store: WorkspaceStore
    let replacing: ConnectionProfile?
    let didPair: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var input = ""
    @State private var link: PairingLink?
    @State private var preview: PairingPreview?
    @State private var access = PairingAccess.readOnly
    @State private var tools = DeveloperAccess()
    @State private var showingScanner = false
    @State private var testing = false
    @State private var authorizing = false
    @State private var issue: String?
    @State private var operation: Task<Void, Never>?

    private var previous: ConnectionProfile? {
        replacing ?? store.directory.profiles.first { $0.baseURL == link?.baseURL }
    }

    var body: some View {
        NavigationView {
            Form {
                Section(footer: Text("在电脑的 T3 Code 设置中打开 Sharing & access → Network access，生成一次性配对链接。")) {
                    if let link {
                        Label(link.baseURL.absoluteString, systemImage: "desktopcomputer")
                            .font(.callout)
                        Button("更换链接") { reset() }
                    } else {
                        Button { showingScanner = true } label: {
                            Label("扫描电脑上的二维码", systemImage: "qrcode.viewfinder")
                        }
                        .accessibilityIdentifier("pair.scan")
                        SecureField("粘贴配对链接", text: $input)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .disableAutocorrection(true)
                            .privacySensitive()
                            .accessibilityIdentifier("pair.link")
                        Button {
                            inspect(UIPasteboard.general.string ?? "")
                        } label: {
                            Label("从剪贴板粘贴并测试", systemImage: "doc.on.clipboard")
                        }
                        .accessibilityIdentifier("pair.paste")
                    }
                    Button { inspect(input) } label: {
                        if testing { ProgressView("正在测试连接…") }
                        else { Text(preview == nil ? "测试连接" : "重新测试连接") }
                    }
                    .disabled(link == nil && input.isEmpty)
                    .accessibilityIdentifier("pair.test")
                }
                .disabled(testing || authorizing)

                if let preview {
                    Section(header: Text("确认电脑")) {
                        Text(preview.label).font(.headline)
                        Text("T3 Code \(preview.serverVersion) · 协议 v2")
                        Text("环境 ID · \(preview.environmentId)").font(.caption).foregroundColor(.secondary)
                        Label(preview.kind == .dpop ? "设备绑定 · 自动续期" : "Bearer 会话", systemImage: "lock.shield")
                        Picker("会话权限", selection: $access) {
                            Text("只读").tag(PairingAccess.readOnly)
                            Text("读取和操作").tag(PairingAccess.interactive)
                            Text("操作与 Git").tag(PairingAccess.sourceControl)
                        }
                        .pickerStyle(.segmented)
                        .accessibilityIdentifier("pair.access")
                        Text("均申请读取会话和电脑文件。发送消息需要操作权限。选择“操作与 Git”还会申请源代码管理写权限，可切换分支和创建工作树。")
                            .font(.footnote).foregroundColor(.secondary)
                    }
                    .disabled(authorizing)
                    Section(header: Text("开发工具"), footer: Text("终端交互可在电脑上执行命令。网页操作可在电脑上打开新的预览。实际可用权限由电脑授权决定。")) {
                        Label("终端", systemImage: "terminal")
                        Picker("终端", selection: $tools.terminal) {
                            Text("关闭").tag(DeveloperAccess.Terminal.disabled)
                            Text("只读").tag(DeveloperAccess.Terminal.read)
                            Text("交互").tag(DeveloperAccess.Terminal.interact)
                        }
                        .pickerStyle(.segmented).accessibilityIdentifier("pair.terminal")
                        Toggle("允许网页操作", isOn: $tools.preview).accessibilityIdentifier("pair.preview")
                    }
                    .disabled(authorizing)
                    Section {
                        if let previous {
                            Text("配对成功后将移除本机「\(previous.label)」的旧授权与缓存。原消息保留在“设置 → 草稿与待核对消息”，仅供查阅。")
                                .font(.footnote).foregroundColor(.orange)
                            if previous.environmentId != preview.environmentId {
                                Text("环境 ID 已改变，请核实电脑身份。").foregroundColor(.red)
                            }
                        }
                        Button { confirm(preview) } label: {
                            if authorizing { ProgressView("正在配对…") }
                            else { Text(previous == nil ? "确认配对" : "确认替换旧配对") }
                        }
                        .disabled(authorizing)
                        .accessibilityIdentifier("pair.confirm")
                    }
                }
                if let issue {
                    Section { Text(issue).foregroundColor(.red).accessibilityIdentifier("pair.error") }
                }
            }
            .navigationTitle(replacing == nil ? "添加电脑" : "重新配对")
            .onAppear {
                if link == nil, let replacing {
                    access = replacing.requestedAccess
                    tools = replacing.developerAccess ?? DeveloperAccess()
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        reset()
                        dismiss()
                    }
                    .disabled(authorizing)
                    .accessibilityIdentifier("pair.cancel")
                }
            }
        }
        .navigationViewStyle(.stack)
        #if DEBUG && targetEnvironment(simulator)
        .onAppear {
            if SimulatorCapture.requested == .pairing, link == nil {
                inspect(SimulatorCapture.sampleLink())
            }
        }
        #endif
        .interactiveDismissDisabled(authorizing)
        .fullScreenCover(isPresented: $showingScanner) {
            ScannerView { result in
                guard showingScanner else { return }
                showingScanner = false
                switch result {
                case .scanned(let value): inspect(value)
                case .unavailable: issue = "无法使用相机，请允许相机访问，或直接粘贴配对链接。"
                case .cancelled: break
                }
            }
        }
        .onDisappear { if !showingScanner && !authorizing { operation?.cancel() } }
    }

    private func reset() {
        operation?.cancel()
        link = nil
        preview = nil
        input = ""
        issue = nil
        testing = false
    }

    private func inspect(_ raw: String) {
        guard !testing && !authorizing else { return }
        input = ""
        issue = nil
        preview = nil
        do {
            let candidate = try link ?? PairingLink(raw)
            link = candidate
            if let replacing, store.directory.profiles.contains(where: { $0.id != replacing.id && $0.baseURL == candidate.baseURL }) {
                issue = "该地址已有配对，请先切换到对应电脑再重新配对。"
                return
            }
            testing = true
            operation = Task {
                do {
                    let result = try await store.service.inspect(candidate)
                    try Task.checkCancellation()
                    preview = result
                } catch is CancellationError { return }
                catch { issue = (error as? T3Error ?? .network).localizedDescription }
                testing = false
            }
        } catch { issue = T3Error.invalidLink.localizedDescription }
    }

    private func confirm(_ result: PairingPreview) {
        guard !authorizing, !testing else { return }
        let oldID = previous?.id
        authorizing = true
        issue = nil
        operation = Task {
            defer { authorizing = false }
            do {
                let authorization = try await store.service.authorize(result, access: access, tools: tools)
                try Task.checkCancellation()
                try await store.install(authorization, replacing: oldID)
                didPair()
                dismiss()
            } catch {
                link = nil
                preview = nil
                issue = (error as? T3Error ?? .exchangeUncertain).localizedDescription
            }
        }
    }
}
