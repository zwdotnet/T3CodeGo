import Foundation

public enum RuntimeMode: String, Codable, CaseIterable, Sendable {
    case approvalRequired = "approval-required"
    case autoAcceptEdits = "auto-accept-edits"
    case auto
    case fullAccess = "full-access"
}

public enum InteractionMode: String, Codable, CaseIterable, Sendable {
    case standard = "default"
    case plan
}

public enum ThreadSetting: Sendable {
    case model(ThreadListing.Model)
    case runtime(RuntimeMode)
    case interaction(InteractionMode)

    public func matches(_ thread: ThreadListing) -> Bool {
        switch self {
        case .model(let selection):
            guard let current = thread.modelSelection else { return false }
            return current.instanceId == selection.instanceId && current.model == selection.model &&
                (current.options ?? []).sorted { $0.id < $1.id } == (selection.options ?? []).sorted { $0.id < $1.id }
        case .runtime(let mode): return thread.runtimeMode == mode.rawValue
        case .interaction(let mode): return thread.interactionMode == mode.rawValue
        }
    }
}

struct SetThreadOption: RPCPayload {
    static let method = MessageDispatch.method
    let type: String
    let commandId = CommandID(UUID().uuidString)!
    let threadId: ThreadID
    var modelSelection: ThreadListing.Model?
    var runtimeMode: RuntimeMode?
    var interactionMode: InteractionMode?

    init(_ change: ThreadSetting, threadId: ThreadID) throws {
        self.threadId = threadId
        switch change {
        case .model(let value):
            guard value.configured else { throw T3Error.modelUnavailable }
            type = "thread.model-selection.set"
            modelSelection = value
        case .runtime(let value):
            type = "thread.runtime-mode.set"
            runtimeMode = value
        case .interaction(let value):
            type = "thread.interaction-mode.set"
            interactionMode = value
        }
    }
}

/// 整个载荷随待确认记录持久化。断线后禁止用第二条 message.dispatch 补发首条消息。
public struct ThreadLaunch: RPCPayload, Decodable, Equatable {
    public static let method = "orchestration.launchThread"
    public struct Message: Codable, Equatable, Sendable {
        public let messageId: MessageID
        public let text: String
        public let attachments: [MessageDispatch.Attachment]
    }
    public struct Workspace: Codable, Equatable, Sendable {
        public enum Kind: String, Codable, Sendable { case root }
        public let type: Kind
    }

    public let commandId: CommandID
    public let threadId: ThreadID
    public let projectId: ProjectID
    public let title: String
    public let generateTitle: Bool
    public let creationSource: MessageDispatch.Source
    public let modelSelection: ThreadListing.Model
    public let runtimeMode: RuntimeMode
    public let interactionMode: InteractionMode
    public let workspaceStrategy: Workspace
    public let initialMessage: Message

    public init(projectId: ProjectID, threadId: ThreadID, model: ThreadListing.Model,
                runtimeMode: RuntimeMode, interactionMode: InteractionMode, text: String,
                attachments: [MessageDispatch.Attachment]) throws {
        guard model.configured else { throw T3Error.modelUnavailable }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !attachments.isEmpty else { throw T3Error.commandRejected }
        commandId = CommandID(UUID().uuidString)!
        self.projectId = projectId
        self.threadId = threadId
        let firstLine = trimmed.split(whereSeparator: \.isNewline).first.map(String.init) ?? attachments.first?.name
        title = String((firstLine ?? "新对话").prefix(64)).trimmingCharacters(in: .whitespacesAndNewlines)
        generateTitle = true
        creationSource = .mobile
        modelSelection = model
        self.runtimeMode = runtimeMode
        self.interactionMode = interactionMode
        workspaceStrategy = Workspace(type: .root)
        initialMessage = Message(messageId: MessageID(UUID().uuidString)!, text: text, attachments: attachments)
    }
}

struct LaunchReceipt: Decodable, Sendable {
    struct Projection: Decodable, Sendable { let thread: ThreadSummary }
    let threadId: ThreadID
    let projection: Projection
}
