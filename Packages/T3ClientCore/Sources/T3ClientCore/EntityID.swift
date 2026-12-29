import Foundation

/// v2 实体 ID 是非空且两端无空白的字符串。区分 ID 种类，保留协议原值。
public struct EntityID<Kind>: Codable, Hashable, Sendable {
    public let rawValue: String

    public init?(_ value: String) {
        guard !value.isEmpty, value == value.trimmingCharacters(in: .whitespacesAndNewlines) else {
            return nil
        }
        rawValue = value
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let value = try container.decode(String.self)
        guard let id = Self(value) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "实体 ID 为空或前后含有空白")
        }
        self = id
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

public enum EntityKind {
    public enum Project {}
    public enum Thread {}
    public enum Command {}
    public enum Run {}
    public enum Message {}
    public enum TurnItem {}
}

public typealias ProjectID = EntityID<EntityKind.Project>
public typealias ThreadID = EntityID<EntityKind.Thread>
public typealias CommandID = EntityID<EntityKind.Command>
public typealias RunID = EntityID<EntityKind.Run>
public typealias MessageID = EntityID<EntityKind.Message>
public typealias TurnItemID = EntityID<EntityKind.TurnItem>
