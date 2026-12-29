import AgentAppCore
import SwiftUI

@main
@MainActor
struct T3CodeGoApp: App {
    private enum Startup {
        case opening
        case ready(StorageCheck, WorkspaceStore)
        case blocked(String)
    }

    @State private var startup = Startup.opening

    init() {
        // 必须先于任何会捕获目录、服务名或通知前缀的单例。
        HostIdentity.configure()
        AppLogger.shared.info("App", "启动 \(AppVersion.fullDisplayString)")
        CrashDiagnostics.shared.install(isDemoMode: false)
        NotificationActionManager.shared.configure(isDemoMode: false)
    }

    var body: some Scene {
        WindowGroup {
            switch startup {
            case .opening:
                ProgressView("正在打开本机数据…").task { await openWorkspace() }
            case .ready(let storageCheck, let workspace):
                RootContainerView(storageCheck: storageCheck, store: workspace)
                    .task { await workspace.start() }
            case .blocked(let message):
                VStack(spacing: 16) {
                    Text("无法打开本机缓存").font(.headline)
                    Text(message).foregroundColor(.secondary).multilineTextAlignment(.center)
                    Button("重试") { startup = .opening }.buttonStyle(.borderedProminent)
                }
                .padding(24)
            }
        }
    }

    private func openWorkspace() async {
        do {
            #if DEBUG && targetEnvironment(simulator)
            if let scene = SimulatorCapture.requested {
                let (check, workspace) = try await scene.makeWorkspace()
                startup = .ready(check, workspace)
                return
            }
            #endif
            let database = try CacheStartup.open()
            startup = .ready(StorageCheck(database: database, defaults: .standard), WorkspaceStore(database: database))
        } catch CacheStartup.Failure.newerVersion {
            startup = .blocked("本机数据来自较新版本。请安装创建该数据的版本或更高版本。")
        } catch {
            startup = .blocked("请解锁设备并检查可用空间后重试。草稿和待核对消息保存在独立的发件箱中。")
        }
    }
}
