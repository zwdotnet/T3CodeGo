import Foundation

/// 一次授权的本地命名空间。地址或身份变化时由新配对分配新的连接 ID。
public struct DeliveryScope: Codable, Hashable, Sendable {
    public let connectionId: UUID
    public let environmentId: String
    public let threadId: ThreadID

    public init(profile: ConnectionProfile, threadId: ThreadID) {
        connectionId = profile.id
        environmentId = profile.environmentId
        self.threadId = threadId
    }
}

/// command 只提交一次。回包序号不参与线程的实时序号或消息确认。
public enum DispatchResult: Equatable, Sendable {
    case submitted(sequence: UInt64)
    case confirmed
}

/// 手机用户提交的 message.dispatch 子集。只允许外部构造纯文本命令。
public struct MessageDispatch: RPCPayload, Decodable, Equatable {
    public static let method = "orchestration.dispatchCommand"

    public enum CommandType: String, Codable, Sendable {
        case messageDispatch = "message.dispatch"
    }

    public enum Creator: String, Codable, Sendable { case user }
    public enum Source: String, Codable, Sendable { case mobile }
    public enum DeliveryIntent: String, Codable, Sendable { case auto }

    public struct DispatchMode: Codable, Equatable, Sendable {
        public enum Kind: String, Codable, Sendable {
            case startImmediately = "start_immediately"
            case queueAfterActive = "queue_after_active"
            case deferStart = "defer_start"
        }
        public let type: Kind
    }

    // 保留上游固定样例中的已有附件描述和模型选择。上传和模型切换各自有独立契约。
    public struct Attachment: Codable, Equatable, Sendable {
        public enum Kind: String, Codable, Sendable { case image, file }

        public struct Origin: Codable, Equatable, Sendable {
            public enum Tag: String, Codable, Sendable { case pastedText = "pasted-text" }
            public let _tag: Tag
        }

        public let type: Kind
        public let id: String
        public let name: String
        public let mimeType: String
        public let sizeBytes: UInt64
        public let source: Origin?
    }

    public struct ModelSelection: Codable, Equatable, Sendable {
        public let instanceId: String
        public let model: String
    }

    public let type: CommandType
    public let createdBy: Creator
    public let creationSource: Source
    public let commandId: CommandID
    public let threadId: ThreadID
    public let messageId: MessageID
    public let text: String
    public let attachments: [Attachment]
    public let modelSelection: ModelSelection?
    public let deliveryIntent: DeliveryIntent?
    public let explicitQueue: Bool?
    public let dispatchMode: DispatchMode

    public init(commandId: CommandID, threadId: ThreadID, messageId: MessageID, text: String,
                mode: DispatchMode.Kind = .startImmediately) {
        type = .messageDispatch
        createdBy = .user
        creationSource = .mobile
        self.commandId = commandId
        self.threadId = threadId
        self.messageId = messageId
        self.text = text
        attachments = []
        modelSelection = nil
        deliveryIntent = nil
        explicitQueue = mode == .queueAfterActive ? true : nil
        dispatchMode = DispatchMode(type: mode)
    }
}

struct RunInterrupt: RPCPayload {
    static let method = MessageDispatch.method
    let type = "run.interrupt"
    let commandId: CommandID
    let threadId: ThreadID
    let runId: RunID
}
