import AgentAppCore

enum HostIdentity {
    static let identity = AgentAppIdentity(
        appName: "T3CodeGo",
        storageDirectoryName: "T3CodeGo",
        keychainService: "dev.t3codego.app",
        keychainSecretPrefix: "t3codego.connection.secret",
        logFileName: "t3codego.log",
        subsystemPrefix: "dev.t3codego",
        notificationPrefix: "t3codego"
    )

    static func configure() {
        AgentAppIdentity.configure(identity)
    }
}
