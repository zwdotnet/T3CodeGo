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
        try self.init(from: decoder, stream: false)
    }

    init(from decoder: Decoder, stream: Bool) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        snapshotSequence = try fields.decode(UInt64.self, forKey: .snapshotSequence)
        projection = try fields.decode(ThreadProjection.self, forKey: .projection)
        if stream {
            historyCursor = try fields.decodeIfPresent(String.self, forKey: .historyCursor)
            hasMoreHistory = try fields.decodeIfPresent(Bool.self, forKey: .hasMoreHistory) ?? (historyCursor != nil)
            latestLocalTurnOrdinal = try fields.decodeIfPresent(UInt64.self, forKey: .latestLocalTurnOrdinal)
        } else {
            // HTTP bounded 的两个键必须存在，空窗口可明确给 null。
            hasMoreHistory = try fields.decode(Bool.self, forKey: .hasMoreHistory)
            historyCursor = try fields.decode(String?.self, forKey: .historyCursor)
            latestLocalTurnOrdinal = try fields.decode(UInt64?.self, forKey: .latestLocalTurnOrdinal)
        }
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
    let runs: [ThreadRun]
    let runtimeRequests: [RuntimeRequest]
    let requestForms: [RequestForm]
    let subagents: [SubagentSummary]
    let providerThreads: [ProviderThread]

    private enum CodingKeys: CodingKey {
        case thread, messages, turnItems, visibleTurnItems, runs, runtimeRequests, subagents, providerThreads
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        thread = try fields.decode(ThreadSummary.self, forKey: .thread)
        messages = try fields.decode([ThreadMessage].self, forKey: .messages)
        visibleTurnItems = try fields.decode([ProjectedTurnItem].self, forKey: .visibleTurnItems)
        runs = try fields.decodeIfPresent([ThreadRun].self, forKey: .runs) ?? []
        let threadID = thread.id
        guard runs.allSatisfy({ $0.threadId == threadID }) else { throw T3Error.threadMismatch }
        runtimeRequests = try fields.decodeIfPresent([RuntimeRequest].self, forKey: .runtimeRequests) ?? []
        guard Set(runtimeRequests.map(\.id)).count == runtimeRequests.count,
              Set(runs.map(\.id)).count == runs.count else { throw T3Error.invalidResponse }
        // 首窗的可见行可能已折叠待处理项。只索引原始条目中的本线程请求。
        let local = try fields.decodeIfPresent([RequestForm.Candidate].self, forKey: .turnItems) ?? []
        requestForms = local.compactMap(\.form).filter { $0.threadId == threadID }
        subagents = try fields.decodeIfPresent([SubagentSummary].self, forKey: .subagents) ?? []
        providerThreads = try fields.decodeIfPresent([ProviderThread].self, forKey: .providerThreads) ?? []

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

struct ProviderThread: Decodable, Sendable {
    let id: String
    let appThreadId: ThreadID?
    let contextUsage: ContextUsage?
}

public struct ContextUsage: Decodable, Equatable, Sendable {
    public let usedTokens: UInt64
    public let maxTokens: UInt64?
    public let totalProcessedTokens: UInt64?
    public let toolUses: UInt64?

    public var percent: Int? {
        guard let maxTokens, maxTokens > 0, usedTokens <= maxTokens else { return nil }
        return Int((Double(usedTokens) * 100 / Double(maxTokens)).rounded())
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
    struct Marker: Decodable, Sendable {}
    struct Context: Decodable, Sendable { let guest: Marker? }

    public enum Role: String, Decodable, Sendable {
        case user, assistant, system
    }

    public let id: MessageID
    public let threadId: ThreadID
    public let role: Role
    public let runId: String?
    public let text: String
    public let streaming: Bool
    let createdAt: String?
    let updatedAt: String?
    let attachments: [QueuedAttachment]?
    let context: Context?
    let notification: Marker?
    let delegatedCompletion: Marker?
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

/// 和主机按同样的顺序计算图片索引。原始工具输出和 base64 正文不进入时间线或本地缓存。
private struct ToolOutputImages: Decodable {
    private struct Part: Decodable {
        private enum Keys: String, CodingKey { case type, mimeType, data, source, media_type }
        let image: Bool

        init(from decoder: Decoder) throws {
            guard let part = try? decoder.container(keyedBy: Keys.self),
                  (try? part.decode(String.self, forKey: .type)) == "image" else {
                image = false
                return
            }
            if let source = try? part.nestedContainer(keyedBy: Keys.self, forKey: .source),
               (try? source.decode(String.self, forKey: .type)) == "base64" {
                image = source.contains(.data) && (try? source.decode(String.self, forKey: .media_type))?.hasPrefix("image/") == true
            } else {
                image = part.contains(.data) && (try? part.decode(String.self, forKey: .mimeType))?.hasPrefix("image/") == true
            }
        }
    }
    private struct Output: Decodable { let content: [Part] }
    let count: Int

    init(from decoder: Decoder) throws {
        let parts: [Part]
        if let output = try? Output(from: decoder) { parts = output.content }
        else if let array = try? [Part](from: decoder) { parts = array }
        else { parts = [try Part(from: decoder)] }
        count = parts.lazy.filter(\.image).prefix(8).count
    }
}

public struct TurnItem: Decodable, Sendable {
    private struct Question: Decodable { let question: String }
    private struct Step: Decodable { let text: String }

    public let id: TurnItemID
    public let threadId: ThreadID
    public let type: String
    public let messageId: MessageID?
    public let text: String?
    public let title: String?
    public let status: String?
    public let streaming: Bool
    public let exitCode: Int?
    let ordinal: UInt64?
    let runId: String?
    let requestId: String?
    let requestForm: RequestForm?
    let subagentId: String?
    let inputIntent: String?
    let isInterimReply: Bool
    let attachments: [QueuedAttachment]?
    let textOmitted: Bool
    let startedAt: String?
    let completedAt: String?
    let updatedAt: String?
    let viewedImagePath: String?
    let outputImageCount: Int

    private enum CodingKeys: CodingKey {
        case id, threadId, type, messageId, text, title, status, streaming, exitCode
        case message, markdown, input, description, fileName, prompt, summary, toolName, pattern
        case ordinal, runId, requestId, subagentId, inputIntent, progress, result, questions, steps, attachments
        case textOmitted, startedAt, completedAt, updatedAt, viewedImagePath, output, phase, delivery
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = try fields.decode(TurnItemID.self, forKey: .id)
        threadId = try fields.decode(ThreadID.self, forKey: .threadId)
        type = try fields.decode(String.self, forKey: .type)
        if type == "assistant_message" {
            let phase = try fields.decodeIfPresent(String.self, forKey: .phase)
            let delivery = try fields.decodeIfPresent(String.self, forKey: .delivery)
            isInterimReply = phase == "commentary" || phase == "partial_answer" || delivery == "async"
        } else {
            isInterimReply = false
        }
        ordinal = try fields.decodeIfPresent(UInt64.self, forKey: .ordinal)
        runId = try fields.decodeIfPresent(String.self, forKey: .runId)
        requestId = try fields.decodeIfPresent(String.self, forKey: .requestId)
        requestForm = try RequestForm.Candidate(from: decoder).form
        subagentId = try fields.decodeIfPresent(String.self, forKey: .subagentId)
        inputIntent = try fields.decodeIfPresent(String.self, forKey: .inputIntent)
        startedAt = try fields.decodeIfPresent(String.self, forKey: .startedAt)
        completedAt = try fields.decodeIfPresent(String.self, forKey: .completedAt)
        updatedAt = try fields.decodeIfPresent(String.self, forKey: .updatedAt)
        textOmitted = try fields.decodeIfPresent(Bool.self, forKey: .textOmitted) ?? false
        viewedImagePath = try fields.decodeIfPresent(String.self, forKey: .viewedImagePath).map(ReadThreadFile.nativePath)
        if type == "dynamic_tool", viewedImagePath == nil {
            outputImageCount = try fields.decodeIfPresent(ToolOutputImages.self, forKey: .output)?.count ?? 0
        } else {
            outputImageCount = 0
        }
        title = try fields.decodeIfPresent(String.self, forKey: .title)
        status = try fields.decodeIfPresent(String.self, forKey: .status)
        streaming = try fields.decodeIfPresent(Bool.self, forKey: .streaming) ?? false
        exitCode = type == "command_execution" ? try fields.decodeIfPresent(Int.self, forKey: .exitCode) : nil
        if type == "user_message" || type == "assistant_message" {
            messageId = try fields.decode(MessageID.self, forKey: .messageId)
            attachments = try fields.decodeIfPresent([QueuedAttachment].self, forKey: .attachments)
        } else {
            messageId = nil
            attachments = nil
        }
        switch type {
        case "user_message", "assistant_message":
            text = try fields.decode(String.self, forKey: .text)
        case "proposed_plan":
            text = try fields.decodeIfPresent(String.self, forKey: .markdown)
        case "reasoning":
            text = try fields.decode(String.self, forKey: .text)
        case "subagent":
            let detail = try fields.decodeIfPresent(String.self, forKey: .result)
                ?? fields.decodeIfPresent(String.self, forKey: .progress)
            text = detail.map { String($0.prefix(180)) }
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
        case "user_input_request":
            text = try fields.decodeIfPresent([Question].self, forKey: .questions)?.map(\.question).joined(separator: "\n")
        case "todo_list":
            text = try fields.decodeIfPresent([Step].self, forKey: .steps)?.map(\.text).joined(separator: "\n")
        default:
            text = nil
        }
    }
}
