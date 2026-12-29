import SwiftUI
import T3ClientCore

/// 用户可以在失去原授权后找回文本。这里没有跨连接发送入口。
@MainActor
struct LocalOutboxView: View {
    let composer: ComposerStore
    let directory: ConnectionDirectory
    let workspace: CachedWorkspace?
    @Environment(\.dismiss) private var dismiss
    @State private var records: [LocalDelivery]?
    @State private var failed = false

    var body: some View {
        NavigationView {
            Group {
                if let records {
                    if records.isEmpty {
                        Text("没有草稿或待核对消息").foregroundColor(.secondary)
                    } else {
                        List(records) { record in
                            Section(header: Text(title(record.id)).textCase(nil)) {
                                if !record.draft.text.isEmpty { entry("草稿", record.draft.text) }
                                ForEach(record.pending, id: \.messageId) { message in
                                    entry("待核对 · " + String(message.messageId.rawValue.prefix(8)), message.text)
                                }
                            }
                        }
                        .privacySensitive()
                    }
                } else if failed {
                    Text("无法读取本机发件箱，请检查本机存储。")
                    Button("重试") { Task { await load() } }
                } else { ProgressView() }
            }
            .navigationTitle("本机发件箱")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
            .task { await load() }
        }
        .navigationViewStyle(.stack)
    }

    private func title(_ scope: DeliveryScope) -> String {
        let profile = directory.profiles.first { $0.id == scope.connectionId && $0.environmentId == scope.environmentId }
        let thread = directory.active?.id == scope.connectionId ? workspace?.snapshot.thread(scope.threadId)?.title : nil
        let name = profile?.label ?? "旧配对 · \(scope.environmentId) · \(scope.connectionId.uuidString.prefix(8))"
        return name + " · " + (thread ?? scope.threadId.rawValue)
    }

    private func entry(_ state: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(state).font(.caption).foregroundColor(.secondary)
            Text(verbatim: text).textSelection(.enabled)
        }
    }

    private func load() async {
        failed = false
        do { records = try await composer.localRecords() }
        catch { failed = true }
    }
}
