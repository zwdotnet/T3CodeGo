import Foundation

/// 版本化缓存和界面只保留用户可见部分。工具只取摘要，不保留原始输入输出对象。
public struct ReadingItem: Codable, Equatable, Identifiable, Sendable {
    public enum Kind: String, Codable, Sendable { case user, assistant, notice, activity }
    public let id: String
    public let kind: Kind
    public internal(set) var text: String
    public internal(set) var streaming: Bool
    public let activityType: String?
    public internal(set) var status: String?
    public internal(set) var decision: String?
    public let exitCode: Int?
    // 旧版缓存没有这些关联字段，仍可离线显示。
    public let messageId: MessageID?
    public internal(set) var attachments: [QueuedAttachment]?
    let local: Bool?
    let runId: String?
    let ordinal: UInt64?
    public let requestId: String?
    let subagentId: String?
    let queuedInput: Bool?

    init(_ row: ProjectedTurnItem) {
        let item = row.item
        local = row.visibility == .local
        messageId = item.messageId
        attachments = item.attachments
        runId = item.runId
        ordinal = item.ordinal
        requestId = item.requestId
        subagentId = item.subagentId
        queuedInput = item.inputIntent == "queued_turn"
        let source = row.sourceThreadId.rawValue
        id = "\(source.utf8.count):\(source)\(row.sourceItemId.rawValue)"
        switch item.type {
        case "user_message": kind = .user
        case "assistant_message", "proposed_plan": kind = .assistant
        case "system_notice", "notification", "run_interrupt_request", "run_interrupt_result": kind = .notice
        default: kind = .activity
        }
        text = item.text ?? item.title ?? ""
        streaming = item.streaming
        activityType = kind == .activity ? item.type : nil
        status = item.status
        exitCode = item.exitCode
    }

    static func messageRowID(_ id: MessageID) -> String {
        "message-" + id.rawValue
    }

    init(_ message: ThreadMessage) {
        local = true
        messageId = message.id
        attachments = message.attachments
        runId = message.runId
        ordinal = nil
        requestId = nil
        subagentId = nil
        queuedInput = nil
        id = Self.messageRowID(message.id)
        switch message.role {
        case .user: kind = .user
        case .assistant: kind = .assistant
        case .system: kind = .notice
        }
        text = message.text
        streaming = message.streaming
        activityType = nil
        status = nil
        exitCode = nil
    }
}

public extension ThreadProjection {
    var readingItems: [ReadingItem] {
        // visibleTurnItems 已经是有序的显示窗口。只有整个可见列表为空才回退到消息。
        if !visibleTurnItems.isEmpty { return visibleTurnItems.map(ReadingItem.init) }
        var seen = Set<MessageID>()
        return messages.compactMap { message in
            guard message.threadId == thread.id, seen.insert(message.id).inserted else { return nil }
            return ReadingItem(message)
        }
    }
}
