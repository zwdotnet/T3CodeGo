import AgentAppCore
import SwiftUI

struct StorageCheckView: View {
    let check: StorageCheck
    @Environment(\.dismiss) private var dismiss
    @State private var status: StorageCheck.Status?
    @State private var isBusy = false

    var body: some View {
        NavigationView {
            Form {
                Section {
                    Text(AgentAppIdentity.current.appName).font(.headline)
                    Text(Bundle.main.bundleIdentifier ?? "—")
                    Text(AppVersion.fullDisplayString)
                        .accessibilityIdentifier("host.version")
                    Text(AppLogger.shared.relativeDisplayPath)
                    Text("通知前缀 · \(AgentAppIdentity.current.notificationPrefix)")
                }
                Section(footer: Text("只写入或移除独立测试记录。重启应用后回到此页，核对偏好设置、钥匙串和 SQLite 是否能读回同一份记录。")) {
                    switch status {
                    case .none:
                        ProgressView()
                    case .empty:
                        Button("写入测试配置") {
                            run { await check.create() }
                        }
                        .accessibilityIdentifier("storage.create")
                    case .verified:
                        Label("三项数据一致", systemImage: "checkmark.circle.fill")
                            .foregroundColor(.green)
                            .accessibilityIdentifier("storage.verified")
                    case .incomplete:
                        Text("无法核对测试配置，请移除后重试。")
                            .foregroundColor(.red)
                            .accessibilityIdentifier("storage.incomplete")
                    }
                    if status == .verified || status == .incomplete {
                        Button("移除测试配置", role: .destructive) {
                            run { await check.remove() }
                        }
                        .accessibilityIdentifier("storage.remove")
                    }
                }
                .disabled(isBusy)
            }
            .navigationTitle("storage.title")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .navigationViewStyle(.stack)
        .task { status = await check.inspect() }
    }

    private func run(_ operation: @escaping () async -> StorageCheck.Status) {
        guard !isBusy else { return }
        isBusy = true
        Task { @MainActor in
            status = await operation()
            isBusy = false
        }
    }
}
