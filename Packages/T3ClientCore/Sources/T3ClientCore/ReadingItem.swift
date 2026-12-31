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
    public internal(set) var runId: String?
    public internal(set) var startedAt: String?
    public internal(set) var completedAt: String?
    public internal(set) var updatedAt: String?
    public let viewedImagePath: String?
    public let outputImageItem: TurnItemID?
    public let outputImageCount: Int?
    public var isInherited: Bool { local == false }
    let ordinal: UInt64?
    public let requestId: String?
    let subagentId: String?
    let queuedInput: Bool?

    init(_ row: ProjectedTurnItem, detail: ThreadMessage? = nil) {
        let item = row.item
        local = row.visibility == .local
        messageId = item.messageId
        attachments = item.attachments
        runId = item.runId
        startedAt = item.startedAt
        completedAt = item.completedAt
        updatedAt = item.updatedAt
        viewedImagePath = item.type == "dynamic_tool" && row.visibility == .local ? item.viewedImagePath : nil
        outputImageItem = item.outputImageCount > 0 && row.visibility == .local ? item.id : nil
        outputImageCount = outputImageItem == nil ? nil : item.outputImageCount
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
        if let detail, local == true, detail.threadId == row.sourceThreadId, detail.id == messageId {
            merge(detail, replaceBody: item.textOmitted || text.isEmpty)
        }
    }

    static func messageRowID(_ id: MessageID) -> String {
        "message-" + id.rawValue
    }

    init(_ message: ThreadMessage) {
        local = true
        messageId = message.id
        attachments = message.attachments
        runId = message.runId
        startedAt = message.createdAt
        updatedAt = message.updatedAt
        viewedImagePath = nil
        outputImageItem = nil
        outputImageCount = nil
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

    /// 消息和时间线镜像可能分两帧到达。缺字段沿用旧值，显式空附件表示移除。
    mutating func merge(_ message: ThreadMessage, replaceBody: Bool) {
        guard (kind == .user && message.role == .user) || (kind == .assistant && message.role == .assistant)
                || (kind == .notice && message.role == .system) else { return }
        if replaceBody {
            text = message.text
            streaming = message.streaming
            attachments = message.attachments ?? attachments
            updatedAt = message.updatedAt ?? updatedAt
        } else {
            attachments = attachments ?? message.attachments
            updatedAt = updatedAt ?? message.updatedAt
        }
        runId = runId ?? message.runId
        startedAt = startedAt ?? message.createdAt
    }
}

public extension ThreadProjection {
    var readingItems: [ReadingItem] {
        // visibleTurnItems 已经是有序的显示窗口。只有整个可见列表为空才回退到消息。
        if !visibleTurnItems.isEmpty {
            let details = Dictionary(messages.filter { $0.threadId == thread.id }.map { ($0.id, $0) },
                                     uniquingKeysWith: { _, last in last })
            return visibleTurnItems.map { row in
                ReadingItem(row, detail: row.item.messageId.flatMap { details[$0] })
            }
        }
        var seen = Set<MessageID>()
        return messages.compactMap { message in
            guard message.threadId == thread.id, seen.insert(message.id).inserted else { return nil }
            return ReadingItem(message)
        }
    }
}
