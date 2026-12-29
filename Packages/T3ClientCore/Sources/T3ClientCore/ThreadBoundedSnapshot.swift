import Foundation

/// /api/orchestration/threads/{threadId}/bounded 的未压缩窗口。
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
    public let worktreePath: String?
    public let branch: String?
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
    public let title: String?
    public let status: String?
    public let streaming: Bool
    public let exitCode: Int?

    private enum CodingKeys: CodingKey {
        case id, threadId, type, messageId, text, title, status, streaming, exitCode
        case message, markdown, input, description, fileName, prompt, summary, toolName, pattern
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = try fields.decode(TurnItemID.self, forKey: .id)
        threadId = try fields.decode(ThreadID.self, forKey: .threadId)
        type = try fields.decode(String.self, forKey: .type)
        title = try fields.decodeIfPresent(String.self, forKey: .title)
        status = try fields.decodeIfPresent(String.self, forKey: .status)
        streaming = try fields.decodeIfPresent(Bool.self, forKey: .streaming) ?? false
        exitCode = type == "command_execution" ? try fields.decodeIfPresent(Int.self, forKey: .exitCode) : nil
        if type == "user_message" || type == "assistant_message" {
            messageId = try fields.decode(MessageID.self, forKey: .messageId)
        } else {
            messageId = nil
        }
        switch type {
        case "user_message", "assistant_message":
            text = try fields.decode(String.self, forKey: .text)
        case "proposed_plan":
            text = try fields.decodeIfPresent(String.self, forKey: .markdown)
        case "system_notice", "run_interrupt_request", "run_interrupt_result":
            text = try fields.decodeIfPresent(String.self, forKey: .message)
        case "notification", "compaction", "handoff":
            text = try fields.decodeIfPresent(String.self, forKey: .summary)
        case "dynamic_tool":
            text = try fields.decodeIfPresent(String.self, forKey: .toolName)
        case "file_search":
            text = try fields.decodeIfPresent(String.self, forKey: .pattern)
        case "command_execution":
            let detail = try fields.decodeIfPresent(String.self, forKey: .description)
                ?? fields.decodeIfPresent(String.self, forKey: .input)
            text = detail.map { String($0.prefix(180)) }
        case "file_change":
            text = try fields.decodeIfPresent(String.self, forKey: .fileName)
        case "approval_request":
            text = try fields.decodeIfPresent(String.self, forKey: .prompt)
        default:
            text = nil
        }
    }
}
