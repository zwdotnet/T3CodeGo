import Foundation

public enum PairingAccess: String, Codable, Sendable {
    case readOnly, interactive, sourceControl

    func scopes(separateFileAccess: Bool) -> [String] {
        var result = ["orchestration:read"]
        if self != .readOnly { result.append("orchestration:operate") }
        if separateFileAccess { result.append("filesystem:read") }
        if self == .sourceControl { result.append("source-control:write") }
        return result
    }
}

public struct DeveloperAccess: Codable, Equatable, Sendable {
    public enum Terminal: String, Codable, Sendable { case disabled, read, interact }
    public var terminal: Terminal
    public var preview: Bool

    public init(terminal: Terminal = .disabled, preview: Bool = false) {
        self.terminal = terminal
        self.preview = preview
    }

    var scopes: [String] {
        var result: [String] = []
        if terminal != .disabled { result.append("terminal:read") }
        if terminal == .interact { result.append("terminal:operate") }
        if preview { result.append("preview:operate") }
        return result
    }
}

public enum TokenKind: String, Codable, Sendable {
    case bearer = "Bearer"
    case dpop = "DPoP"

    var method: String { self == .dpop ? "dpop-access-token" : "bearer-access-token" }
}

/// 可存入普通配置的连接元数据。每次新授权分配新的命名空间，续期保留原 ID。
public struct ConnectionProfile: Codable, Identifiable, Equatable, Sendable {
    public let id: UUID
    public let baseURL: URL
    public let environmentId: String
    public let label: String
    public let serverVersion: String
    public let requestedAccess: PairingAccess
    public internal(set) var developerAccess: DeveloperAccess?
}

public struct PairingPreview: Sendable {
    public var baseURL: URL { link.baseURL }
    public let label: String
    public let environmentId: String
    public let serverVersion: String
    public let kind: TokenKind
    let separateFileAccess: Bool
    let link: PairingLink
}

public struct SessionAccess: Equatable, Sendable {
    public internal(set) var canOperate: Bool
    public let kind: TokenKind
    public internal(set) var canReadFiles = false
    public internal(set) var canWriteGit = false
    public internal(set) var uploads = UploadLimits()
    public internal(set) var canReadTerminal = false
    public internal(set) var canOperateTerminal = false
    public internal(set) var canOperatePreview = false
    public internal(set) var serverBrowser = false
}

/// 宿主提供按连接隔离的 Keychain 实现。写入失败时原条目必须仍然可读。
public protocol CredentialVault: Sendable {
    func read(for id: UUID) throws -> Data?
    func save(_ data: Data, for id: UUID) throws
    func remove(for id: UUID) throws
}

struct EnvironmentDescriptor: Decodable {
    struct Capabilities: Decodable {
        struct Files: Decodable { let maxUploadBytes: UInt64 }
        let accessTokenRenewal: Bool?
        let attachmentUploads: Bool?
        let fileAttachments: Files?
        let questionAttachments: Bool?
        let serverBrowser: Bool?
    }
    let environmentId: String
    let serverVersion: String
    let label: String
    let orchestrationProtocolVersion: Int?
    let capabilities: Capabilities
}

struct TokenResponse: Decodable {
    static let accessType = "urn:ietf:params:oauth:token-type:access_token"
    let accessToken: String
    let kind: TokenKind
    let issuedType: String
    let expiresIn: Double
    let scope: String

    private enum CodingKeys: String, CodingKey {
        case accessToken = "access_token", kind = "token_type", issuedType = "issued_token_type"
        case expiresIn = "expires_in", scope
    }
}

struct SessionState: Decodable {
    struct Auth: Decodable {
        let sessionMethods: [String]
        let serverUpdateScope: String?
    }
    let auth: Auth
    let authenticated: Bool
    let sessionMethod: String?
    let sessionId: String?
    let permissions: [String]
    let separateFileAccess: Bool

    private enum CodingKeys: CodingKey { case auth, authenticated, sessionMethod, sessionId, permissions, scopes }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        auth = try fields.decode(Auth.self, forKey: .auth)
        authenticated = try fields.decode(Bool.self, forKey: .authenticated)
        sessionMethod = try fields.decodeIfPresent(String.self, forKey: .sessionMethod)
        sessionId = try fields.decodeIfPresent(String.self, forKey: .sessionId)
        // 对齐官方 sessionGrantsScope。仅旧版服务端把文件读取并入会话读取。
        separateFileAccess = fields.contains(.permissions) || auth.serverUpdateScope != nil
        if fields.contains(.permissions) {
            permissions = try fields.decode([String].self, forKey: .permissions)
        } else {
            permissions = try fields.decodeIfPresent([String].self, forKey: .scopes) ?? []
        }
    }

    func access(for grant: SessionGrant) throws -> SessionAccess {
        guard authenticated else { throw T3Error.sessionExpired }
        guard sessionMethod == grant.kind.method, sessionId?.isEmpty != true,
              grant.sessionId == nil || sessionId == grant.sessionId else { throw T3Error.sessionChanged }
        guard permissions.contains("orchestration:read") else { throw T3Error.readDenied }
        let canOperate = grant.profile.requestedAccess != .readOnly && permissions.contains("orchestration:operate")
        let canReadFiles = permissions.contains("filesystem:read") || !separateFileAccess
        let git = canOperate && grant.profile.requestedAccess == .sourceControl && permissions.contains("source-control:write")
        let tools = grant.profile.developerAccess ?? DeveloperAccess()
        var access = SessionAccess(canOperate: canOperate, kind: grant.kind, canReadFiles: canReadFiles, canWriteGit: git)
        access.canReadTerminal = tools.terminal != .disabled && permissions.contains("terminal:read")
        access.canOperateTerminal = access.canReadTerminal && tools.terminal == .interact && permissions.contains("terminal:operate")
        access.canOperatePreview = tools.preview && permissions.contains("preview:operate")
        return access
    }
}

struct SessionGrant: Codable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let profile: ConnectionProfile
    let kind: TokenKind
    let token: String
    let deviceKey: Data?
    let expiresAt: Date
    let renewalDate: Date
    var sessionId: String?
    var description: String { "T3 会话（\(kind.rawValue)）" }
    var debugDescription: String { description }

    init(profile: ConnectionProfile, response: TokenResponse, key: Data?, now: Date) throws {
        guard response.issuedType == TokenResponse.accessType, response.expiresIn > 0,
              response.expiresIn.isFinite, !response.accessToken.isEmpty,
              response.accessToken.utf8.allSatisfy({ (33...126).contains($0) }) else { throw T3Error.invalidResponse }
        guard (response.kind == .dpop) == (key != nil) else { throw T3Error.proofRejected }
        guard response.scope.split(separator: " ").contains("orchestration:read") else { throw T3Error.readDenied }
        self.profile = profile
        kind = response.kind
        token = response.accessToken
        deviceKey = key
        expiresAt = now.addingTimeInterval(response.expiresIn)
        renewalDate = expiresAt.addingTimeInterval(-min(300, response.expiresIn / 5))
    }

    func persist(in vault: any CredentialVault) throws {
        do { try vault.save(JSONEncoder().encode(self), for: profile.id) }
        catch { throw T3Error.keychain }
    }

    static func restore(for profile: ConnectionProfile, from vault: any CredentialVault) throws -> Self {
        guard let data = try vault.read(for: profile.id), let saved = try? JSONDecoder().decode(Self.self, from: data)
        else { throw T3Error.keychain }
        guard saved.profile == profile, (saved.kind == .dpop) == (saved.deviceKey != nil) else {
            throw T3Error.sessionChanged
        }
        return saved
    }
}

/// 配对响应先在内存中核对会话，宿主确认本次操作仍有效时才提交。
public struct AuthorizedConnection: Sendable {
    public var profile: ConnectionProfile { grant.profile }
    public let access: SessionAccess
    let grant: SessionGrant

    public func persist(in vault: any CredentialVault) throws { try grant.persist(in: vault) }
}
