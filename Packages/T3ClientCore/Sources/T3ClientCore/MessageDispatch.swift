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

/// 手机用户提交的 message.dispatch 子集。附件只携带已上传的引用。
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

    public struct Attachment: Codable, Equatable, Identifiable, Sendable {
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

        private enum CodingKeys: CodingKey { case type, id, name, mimeType, sizeBytes, fullSizeBytes, source }

        init(type: Kind, id: String, name: String, mimeType: String, sizeBytes: UInt64) {
            self.type = type
            self.id = id
            self.name = name
            self.mimeType = mimeType
            self.sizeBytes = sizeBytes
            source = nil
        }

        public init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            type = try fields.decode(Kind.self, forKey: .type)
            id = try fields.decode(String.self, forKey: .id)
            name = try fields.decode(String.self, forKey: .name)
            mimeType = try fields.decode(String.self, forKey: .mimeType)
            sizeBytes = try fields.decodeIfPresent(UInt64.self, forKey: .fullSizeBytes)
                ?? fields.decode(UInt64.self, forKey: .sizeBytes)
            source = try fields.decodeIfPresent(Origin.self, forKey: .source)
        }

        public func encode(to encoder: Encoder) throws {
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encode(type, forKey: .type)
            try fields.encode(id, forKey: .id)
            try fields.encode(name, forKey: .name)
            try fields.encode(mimeType, forKey: .mimeType)
            // v2 大文件仍给旧客户端发送 50 MiB 的兼容尺寸。
            let legacyLimit: UInt64 = 50 * 1024 * 1024
            try fields.encode(min(sizeBytes, legacyLimit), forKey: .sizeBytes)
            if sizeBytes > legacyLimit { try fields.encode(sizeBytes, forKey: .fullSizeBytes) }
            try fields.encodeIfPresent(source, forKey: .source)
        }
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
                attachments: [Attachment] = [],
                mode: DispatchMode.Kind = .startImmediately) {
        type = .messageDispatch
        createdBy = .user
        creationSource = .mobile
        self.commandId = commandId
        self.threadId = threadId
        self.messageId = messageId
        self.text = text
        self.attachments = attachments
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
