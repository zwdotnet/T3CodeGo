import Foundation

public struct ApprovalPrompt: Decodable, Equatable, Sendable {
    public struct Option: Decodable, Equatable, Identifiable, Sendable {
        public let decision: String
        public let label: String
        public let warning: String?
        let scope: String?
        public var id: String { decision }
    }

    public struct PushHooks: Decodable, Equatable, Sendable {
        public struct Hook: Decodable, Equatable, Sendable {
            public let name: String
            public let command: String
        }
        public let branch: String
        public let files: [String]
        public let commands: [Hook]
    }

    public let requestKind: String
    public let prompt: String?
    public let reason: String?
    public let appName: String?
    public let fullAccessOverride: String?
    public let pushHooks: PushHooks?
    private let options: [Option]?

    public var choices: [Option] {
        // 仅缺省时采用官方默认值。空数组表示没有可用决定。
        guard let options else {
            return [Option(decision: "cancel", label: "取消", warning: nil, scope: nil),
                    Option(decision: "decline", label: "拒绝", warning: nil, scope: nil),
                    Option(decision: "acceptForSession", label: "本次会话始终允许", warning: nil, scope: nil),
                    Option(decision: "accept", label: "允许一次", warning: nil, scope: nil)]
        }
        let allowed = ["accept", "acceptForSession", "acceptAlways", "decline", "cancel"]
        // 手机没有 settings:write。命令只带 decision，不能区分含义不同的同名决定。
        let counts = Dictionary(grouping: options, by: \.decision)
        return options.filter {
            allowed.contains($0.decision) && counts[$0.decision]?.count == 1 && $0.scope == nil &&
                !$0.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }
}

public struct InputQuestion: Decodable, Equatable, Identifiable, Sendable {
    public struct Option: Decodable, Equatable, Identifiable, Sendable {
        public let label: String
        public let description: String?
        public let preview: String?
        let value: String?
        // 选项的实际值可以含空白。只有省略 value 才使用显示标签。
        public var id: String { value ?? label }
    }

    public let id: String
    public let header: String
    public let question: String
    public let options: [Option]
    public let initialAnswer: String?
    public let minSelections: Int?
    private let multiSelect: Bool?
    private let allowCustomAnswer: Bool?
    private let required: Bool?

    public var multiple: Bool { multiSelect == true }
    public var optional: Bool { required == false || (multiple && required == nil) }
    public var acceptsText: Bool {
        allowCustomAnswer != false && !(multiple && required == true && minSelections != nil)
    }

    var valid: Bool {
        !id.isEmpty && !question.isEmpty && Set(options.map(\.id)).count == options.count &&
            (minSelections ?? 1) > 0
    }
}

/// 用题目 ID 维护草稿，避免题目重排后把输入交给另一题。
public struct QuestionDraft: Equatable, Sendable {
    public private(set) var selections: [String] = []
    public private(set) var text: String

    public init(for question: InputQuestion) {
        text = question.acceptsText ? question.initialAnswer ?? "" : ""
    }

    public mutating func select(_ option: InputQuestion.Option, in question: InputQuestion) {
        guard question.options.contains(option) else { return }
        text = ""
        if let index = selections.firstIndex(of: option.id) {
            if question.multiple || question.optional { selections.remove(at: index) }
        } else if question.multiple {
            selections.append(option.id)
        } else {
            selections = [option.id]
        }
    }

    public mutating func write(_ value: String, in question: InputQuestion) {
        guard question.acceptsText else { return }
        text = value
        if !value.isEmpty { selections.removeAll() }
    }

    func answer(for question: InputQuestion) -> QuestionAnswer? {
        if question.acceptsText {
            let value = question.initialAnswer == nil ? text.trimmingCharacters(in: .whitespacesAndNewlines) : text
            if !value.isEmpty { return .single(value) }
        }
        guard selections.allSatisfy({ value in question.options.contains { $0.id == value } }) else { return nil }
        if question.optional && question.options.isEmpty { return .single("") }
        if question.multiple {
            if selections.isEmpty && question.optional { return .multiple([]) }
            guard selections.count >= (question.minSelections ?? 1) else { return nil }
            return .multiple(selections)
        }
        guard selections.count == 1, let value = selections.first else { return nil }
        return .single(value)
    }
}

enum QuestionAnswer: Encodable, Equatable, Sendable {
    case single(String)
    case multiple([String])

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .single(let value): try container.encode(value)
        case .multiple(let values): try container.encode(values)
        }
    }
}

/// 仅从本地条目取问题或审批内容。回复能力和状态由 runtimeRequests 提供。
struct RequestForm: Decodable, Equatable, Sendable {
    struct Candidate: Decodable {
        let form: RequestForm?
        private enum Keys: CodingKey { case type }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Keys.self)
            let type = try fields.decode(String.self, forKey: .type)
            if type == "approval_request" || type == "user_input_request" {
                // 不完整或新格式的卡片仍可供阅读，不能据此构造命令。
                form = try? RequestForm(from: decoder)
            } else { form = nil }
        }
    }

    let id: TurnItemID
    let threadId: ThreadID
    let nodeId: String?
    let providerTurnId: String?
    let requestId: String
    let ordinal: UInt64?
    let approval: ApprovalPrompt?
    let questions: [InputQuestion]?

    private enum Keys: CodingKey { case id, threadId, nodeId, providerTurnId, requestId, ordinal, type, questions }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Keys.self)
        id = try fields.decode(TurnItemID.self, forKey: .id)
        threadId = try fields.decode(ThreadID.self, forKey: .threadId)
        nodeId = try fields.decodeIfPresent(String.self, forKey: .nodeId)
        providerTurnId = try fields.decodeIfPresent(String.self, forKey: .providerTurnId)
        requestId = try fields.decode(String.self, forKey: .requestId)
        ordinal = try fields.decodeIfPresent(UInt64.self, forKey: .ordinal)
        if try fields.decode(String.self, forKey: .type) == "approval_request" {
            approval = try ApprovalPrompt(from: decoder)
            questions = nil
        } else {
            approval = nil
            let input = try fields.decode([InputQuestion].self, forKey: .questions)
            guard !input.isEmpty, input.allSatisfy(\.valid), Set(input.map(\.id)).count == input.count else {
                throw T3Error.invalidResponse
            }
            questions = input
        }
    }

    func matches(_ request: RuntimeRequest) -> Bool {
        guard !requestId.isEmpty, requestId == request.id, nodeId != nil, nodeId == request.nodeId,
              providerTurnId == nil || request.providerTurnId == nil || providerTurnId == request.providerTurnId
        else { return false }
        if request.kind == "user_input" { return questions != nil }
        let supported = ["command", "file-read", "file-change", "mcp-elicitation", "permission"]
        return supported.contains(request.kind) && approval?.requestKind == request.kind
    }
}
