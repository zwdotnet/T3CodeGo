import Foundation

/// /api/orchestration/threads/{threadId}/bounded 的未压缩窗口。只解码 M0 阅读所需的投影。
public struct ThreadBoundedSnapshot: Decodable, Sendable {
    public let snapshotSequence: UInt64
    public let projection: ThreadProjection
    public let historyCursor: String?
    public let hasMoreHistory: Bool
    public let latestLocalTurnOrdinal: UInt64?

    private enum CodingKeys: CodingKey {
        case snapshotSequence, projection, historyCursor, hasMoreHistory, latestLocalTurnOrdinal
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        snapshotSequence = try fields.decode(UInt64.self, forKey: .snapshotSequence)
        projection = try fields.decode(ThreadProjection.self, forKey: .projection)
        hasMoreHistory = try fields.decode(Bool.self, forKey: .hasMoreHistory)
        // bounded 的两个键必须存在，空窗口可明确给 null。游标按原值保存。
        historyCursor = try fields.decode(String?.self, forKey: .historyCursor)
        latestLocalTurnOrdinal = try fields.decode(UInt64?.self, forKey: .latestLocalTurnOrdinal)
        if let cursor = historyCursor {
            guard !cursor.isEmpty, cursor == cursor.trimmingCharacters(in: .whitespacesAndNewlines) else {
                throw DecodingError.dataCorruptedError(forKey: .historyCursor, in: fields,
                                                       debugDescription: "无效的历史游标")
            }
        } else if hasMoreHistory {
            throw DecodingError.dataCorruptedError(forKey: .historyCursor, in: fields,
                                                   debugDescription: "仍有历史记录却缺少游标")
        }
    }
}

public struct ThreadProjection: Decodable, Sendable {
    public let thread: ThreadSummary
    public let messages: [ThreadMessage]
    public let visibleTurnItems: [ProjectedTurnItem]

    private enum CodingKeys: CodingKey {
        case thread, messages, visibleTurnItems
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        thread = try fields.decode(ThreadSummary.self, forKey: .thread)
        messages = try fields.decode([ThreadMessage].self, forKey: .messages)
        visibleTurnItems = try fields.decode([ProjectedTurnItem].self, forKey: .visibleTurnItems)

        // 继承条目允许来自另一个线程。本地条目的来源和内容必须属于当前线程。
        var seen: [ThreadID: Set<TurnItemID>] = [:]
        for row in visibleTurnItems {
            guard row.sourceItemId == row.item.id,
                  row.visibility != .local || (row.sourceThreadId == thread.id && row.item.threadId == thread.id),
                  seen[row.sourceThreadId, default: []].insert(row.sourceItemId).inserted else {
                throw DecodingError.dataCorruptedError(forKey: .visibleTurnItems, in: fields,
                                                       debugDescription: "可见条目的来源冲突或 ID 重复")
            }
        }
    }
}

public struct ThreadSummary: Decodable, Sendable {
    public let id: ThreadID
    public let projectId: ProjectID
    public let title: String
}

public struct ThreadMessage: Decodable, Sendable {
    public enum Role: String, Decodable, Sendable {
        case user, assistant, system
    }

    public let id: MessageID
    public let threadId: ThreadID
    public let role: Role
    public let text: String
    public let streaming: Bool
}

public struct ProjectedTurnItem: Decodable, Sendable {
    public enum Visibility: String, Decodable, Sendable {
        case local, inherited, synthetic
    }

    public let position: UInt64
    public let visibility: Visibility
    public let sourceThreadId: ThreadID
    public let sourceItemId: TurnItemID
    public let item: TurnItem
}

public struct TurnItem: Decodable, Sendable {
    public let id: TurnItemID
    public let threadId: ThreadID
    public let type: String
    public let messageId: MessageID?
    public let text: String?

    private enum CodingKeys: CodingKey {
        case id, threadId, type, messageId, text
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = try fields.decode(TurnItemID.self, forKey: .id)
        threadId = try fields.decode(ThreadID.self, forKey: .threadId)
        type = try fields.decode(String.self, forKey: .type)
        switch type {
        case "user_message", "assistant_message":
            messageId = try fields.decode(MessageID.self, forKey: .messageId)
            text = try fields.decode(String.self, forKey: .text)
        default:
            // 工具、思考及其他条目保留自身 ID 和顺序，不能要求它们拥有消息 ID。
            messageId = nil
            text = nil
        }
    }
}
