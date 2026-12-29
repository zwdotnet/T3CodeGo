public enum OrchestrationV2 {
    public static let version = 2
    public static let versionHeader = "x-t3-orchestration-protocol"
}

public protocol RPCPayload: Encodable, Sendable {
    static var method: String { get }
}

/// 使用载荷类型绑定方法名。Effect RPC 要求外层请求 ID 编成字符串。
public struct RPCRequest<Payload: RPCPayload>: Encodable, Sendable {
    public let _tag = "Request"
    public let id: String
    public let tag: String
    public let payload: Payload
    public let headers: [[String]] = []

    public init(id: UInt64, payload: Payload) {
        self.id = String(id)
        tag = Payload.method
        self.payload = payload
    }
}

public struct SubscribeShell: RPCPayload {
    public static let method = "orchestration.subscribeShell"
    public let afterSequence: UInt64
    public let httpSnapshotFallback = true
    public let requestCompletionMarker = true

    public init(afterSequence: UInt64) {
        self.afterSequence = afterSequence
    }
}

public struct SubscribeThread: RPCPayload, Decodable {
    public static let method = "orchestration.subscribeThread"
    public let threadId: ThreadID
    public let afterSequence: UInt64?
    public let requestCompletionMarker: Bool?
    public let acceptBoundedSnapshot: Bool?

    public init(threadId: ThreadID, afterSequence: UInt64? = nil) {
        self.threadId = threadId
        self.afterSequence = afterSequence
        requestCompletionMarker = true
        acceptBoundedSnapshot = true
    }
}
