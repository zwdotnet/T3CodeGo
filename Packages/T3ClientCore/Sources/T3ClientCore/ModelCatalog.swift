import Foundation

public extension ThreadListing {
    struct Model: Codable, Equatable, Sendable {
        public struct Option: Codable, Equatable, Sendable {
            public enum Value: Codable, Equatable, Sendable {
                case text(String)
                case flag(Bool)

                public init(from decoder: Decoder) throws {
                    let field = try decoder.singleValueContainer()
                    if let flag = try? field.decode(Bool.self) { self = .flag(flag) }
                    else { self = .text(try field.decode(String.self)) }
                }

                public func encode(to encoder: Encoder) throws {
                    var field = encoder.singleValueContainer()
                    switch self {
                    case .text(let text): try field.encode(text)
                    case .flag(let flag): try field.encode(flag)
                    }
                }
            }
            public let id: String
            public let value: Value
        }

        public let instanceId: String?
        public let model: String
        public let options: [Option]?
        public var configured: Bool { instanceId?.isEmpty == false && !model.isEmpty }

        private enum CodingKeys: CodingKey { case instanceId, model, options }
        private enum Legacy: CodingKey { case provider }

        public init(instanceId: String, model: String, options: [Option]? = nil) {
            self.instanceId = instanceId
            self.model = model
            self.options = options
        }

        public init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            instanceId = try fields.decodeIfPresent(String.self, forKey: .instanceId)
                ?? decoder.container(keyedBy: Legacy.self).decodeIfPresent(String.self, forKey: .provider)
            model = try fields.decode(String.self, forKey: .model)
            if let legacy = try? fields.decode([String: Option.Value].self, forKey: .options) {
                options = legacy.keys.sorted().compactMap { id in legacy[id].map { Option(id: id, value: $0) } }
            } else {
                options = try fields.decodeIfPresent([Option].self, forKey: .options)
            }
        }

        public func setting(_ descriptor: ModelCatalog.Descriptor, to value: String?) -> Self {
            guard let instanceId, descriptor.isReasoning,
                  value == nil || descriptor.options?.contains(where: { $0.id == value }) == true else { return self }
            var updated = (options ?? []).filter { $0.id != descriptor.id }
            if let value { updated.append(Option(id: descriptor.id, value: .text(value))) }
            return Self(instanceId: instanceId, model: model, options: updated)
        }

        public func value(for id: String) -> String? {
            guard case .text(let value) = options?.last(where: { $0.id == id })?.value else { return nil }
            return value
        }
    }
}

/// 只投影当前工作区的可用模型、推理选项和斜杠命令。其余服务端配置不落盘。
public struct ModelCatalog: Decodable, Sendable {
    public struct Descriptor: Decodable, Identifiable, Sendable {
        public struct Choice: Decodable, Identifiable, Sendable {
            public let id: String
            public let label: String
            public let isDefault: Bool?
        }
        public let id: String
        public let label: String
        public let options: [Choice]?
        private let currentValue: ThreadListing.Model.Option.Value?
        private let type: String
        private let role: String?
        var isReasoning: Bool {
            type == "select" && options?.isEmpty == false &&
                (role == "reasoning" || (role == nil && ["reasoningEffort", "reasoning_effort", "effort"].contains(id)))
        }

        /// 与桌面端相同，优先本会话显式值，再取提供方当前值和标记的默认档位。
        public func selectedChoice(for selection: ThreadListing.Model) -> Choice? {
            guard let options else { return nil }
            if let explicit = selection.value(for: id), let match = options.first(where: { $0.id == explicit }) {
                return match
            }
            if case .text(let current) = currentValue, let match = options.first(where: { $0.id == current }) {
                return match
            }
            return options.first { $0.isDefault == true } ?? (options.count == 1 ? options.first : nil)
        }
    }

    public struct Model: Decodable, Identifiable, Sendable {
        struct Capabilities: Decodable, Sendable {
            let optionDescriptors: [Descriptor]?
            let optionProfileId: String?
        }
        public var id: String { slug }
        public let slug: String
        public let name: String
        public let isDefault: Bool?
        let capabilities: Capabilities?
        let aliases: [String]?
        let supportsTextGeneration: Bool?
    }

    public struct SlashCommand: Decodable, Identifiable, Sendable {
        public var id: String { name }
        public var token: String { name.hasPrefix("/") ? name : "/" + name }
        public let name: String
        public let description: String?
    }

    public struct Provider: Decodable, Identifiable, Sendable {
        struct Workspace: Decodable, Sendable {
            let cwd: String
            let models: [Model]?
            let optionDescriptors: [Descriptor]?
            let slashCommands: [SlashCommand]?
        }
        public var id: String { instanceId }
        public var label: String { displayName ?? instanceId }
        public let instanceId: String
        public let supportedRuntimeModes: [String]?
        public let showInteractionModeToggle: Bool?
        let displayName: String?
        let enabled: Bool
        let installed: Bool
        let availability: String?
        let supportsTextGeneration: Bool?
        let models: [Model]
        let slashCommands: [SlashCommand]?
        let workspaceSnapshots: [Workspace]?

        func snapshot(_ cwd: String) -> Workspace? { workspaceSnapshots?.first { $0.cwd == cwd } }

        public func models(in cwd: String) -> [Model] {
            (snapshot(cwd)?.models ?? models).filter { $0.supportsTextGeneration != false }
        }

        public func commands(in cwd: String) -> [SlashCommand] {
            snapshot(cwd)?.slashCommands ?? slashCommands ?? []
        }

        public func model(_ slug: String, in cwd: String) -> Model? {
            models(in: cwd).first { $0.slug == slug || $0.aliases?.contains(slug) == true }
        }
    }

    private struct Entry: Decodable {
        let value: Provider?
        init(from decoder: Decoder) throws { value = try? Provider(from: decoder) }
    }
    public let providers: [Provider]
    private let profiles: [String: [Descriptor]]
    private enum Keys: CodingKey { case providers, modelCapabilityProfiles }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Keys.self)
        providers = try fields.decode([Entry].self, forKey: .providers).compactMap(\.value).filter {
            $0.enabled && $0.installed && $0.availability != "unavailable" && $0.supportsTextGeneration != false
        }
        profiles = try fields.decodeIfPresent([String: [Descriptor]].self, forKey: .modelCapabilityProfiles) ?? [:]
    }

    public func provider(for selection: ThreadListing.Model?) -> Provider? {
        providers.first { $0.id == selection?.instanceId }
    }

    public func reasoning(for selection: ThreadListing.Model?, in cwd: String) -> [Descriptor] {
        guard let selection, let provider = provider(for: selection),
              let model = provider.model(selection.model, in: cwd) else { return [] }
        let shared = model.capabilities?.optionProfileId.flatMap { profiles[$0] }
        let descriptors = model.capabilities?.optionDescriptors ?? shared ?? provider.snapshot(cwd)?.optionDescriptors
        return (descriptors ?? []).filter(\.isReasoning)
    }

    public func defaultSelection(in project: ProjectSummary) -> ThreadListing.Model? {
        let cwd = project.workspaceRoot
        if let preferred = project.defaultModelSelection,
           provider(for: preferred)?.model(preferred.model, in: cwd) != nil { return preferred }
        for provider in providers {
            if let model = provider.models(in: cwd).first(where: { $0.isDefault == true }) {
                return ThreadListing.Model(instanceId: provider.id, model: model.slug)
            }
        }
        return nil
    }
}

struct ReadModelCatalog: RPCPayload { static let method = "server.getConfig" }
