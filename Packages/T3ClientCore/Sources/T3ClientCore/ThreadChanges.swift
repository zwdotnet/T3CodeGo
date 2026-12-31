import Foundation

struct ThreadRun: Decodable, Sendable {
    let id: RunID
    let threadId: ThreadID
    let userMessageId: MessageID?
    let ordinal: UInt64
    let status: String
    let queuePosition: Int?
    let queueHeld: Bool?
    let steerWhenReadyRunId: RunID?
    let requestedAt: String?
    let workStartedAt: String?
    let startedAt: String?
    let completedAt: String?

    var start: String? { workStartedAt ?? startedAt ?? requestedAt }

    var active: Bool { status == "queued" || interruptible }
    var interruptible: Bool { ["preparing", "starting", "running", "waiting"].contains(status) }

    var issue: ReadingItem.RunIssue? {
        switch status {
        case "failed": return .failed
        case "interrupted", "cancelled": return .interrupted
        default: return nil
        }
    }
}

struct RuntimeRequest: Decodable, Equatable, Sendable {
    struct Capability: Decodable, Equatable, Sendable {
        let type: String
        let providerSessionId: String?
        let supportsFeedback: Bool?
        let reason: String?
    }

    let id: String
    let nodeId: String?
    let providerTurnId: String?
    let kind: String
    let status: String
    let decision: String?
    let responseCapability: Capability?

    var finished: Bool { ["resolved", "expired", "cancelled"].contains(status) }
}

struct SubagentSummary: Decodable, Sendable {
    let id: String
    let threadId: ThreadID
    let status: String
    let title: String?
}

enum ThreadChange: Decodable, Sendable {
    case synchronized
    case snapshot(ThreadBoundedSnapshot)
    case event(UInt64, ThreadID?, Mutation)

    enum Mutation: Sendable {
        case message(ThreadMessage)
        case item(TurnItem)
        case run(ThreadRun)
        case request(RuntimeRequest)
        case subagent(SubagentSummary)
        case providerThread(ProviderThread)
        case skipped
    }

    private enum Keys: CodingKey { case kind, sequence, event, eventType, threadId, type, payload }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Keys.self)
        switch try fields.decode(String.self, forKey: .kind) {
        case "synchronized": self = .synchronized
        case "snapshot": self = .snapshot(try ThreadBoundedSnapshot(from: decoder, stream: true))
        case "unknown-event":
            _ = try fields.decode(String.self, forKey: .eventType)
            self = .event(try fields.decode(UInt64.self, forKey: .sequence), nil, .skipped)
        case "event":
            let sequence = try fields.decode(UInt64.self, forKey: .sequence)
            let event = try fields.nestedContainer(keyedBy: Keys.self, forKey: .event)
            let thread = try event.decodeIfPresent(ThreadID.self, forKey: .threadId)
            let mutation: Mutation
            switch try event.decode(String.self, forKey: .type) {
            case "message.updated": mutation = .message(try event.decode(ThreadMessage.self, forKey: .payload))
            case "turn-item.updated": mutation = .item(try event.decode(TurnItem.self, forKey: .payload))
            case "run.created", "run.updated": mutation = .run(try event.decode(ThreadRun.self, forKey: .payload))
            case "runtime-request.updated": mutation = .request(try event.decode(RuntimeRequest.self, forKey: .payload))
            case "subagent.updated": mutation = .subagent(try event.decode(SubagentSummary.self, forKey: .payload))
            case "provider-thread.updated": mutation = .providerThread(try event.decode(ProviderThread.self, forKey: .payload))
            default:
                self = .event(sequence, thread, .skipped)
                return
            }
            guard thread != nil else { throw T3Error.liveProtocol }
            self = .event(sequence, thread, mutation)
        default: throw T3Error.liveProtocol
        }
    }
}
