import AgentAppCore
import SwiftUI

@main
@MainActor
struct T3CodeGoApp: App {
    private let storageCheck: StorageCheck

    init() {
        // 必须先于任何会捕获目录、服务名或通知前缀的单例。
        HostIdentity.configure()
        AppLogger.shared.info("App", "启动 \(AppVersion.fullDisplayString)")
        CrashDiagnostics.shared.install(isDemoMode: false)
        storageCheck = StorageCheck(database: .shared, defaults: .standard)
        NotificationActionManager.shared.configure(isDemoMode: false)
    }

    var body: some Scene {
        WindowGroup {
            RootContainerView(storageCheck: storageCheck)
        }
    }
}
