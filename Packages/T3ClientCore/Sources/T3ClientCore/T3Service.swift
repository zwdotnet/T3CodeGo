import Foundation

public struct T3Service: Sendable {
    let http: EnvironmentHTTP
    let now: @Sendable () -> Date

    #if canImport(CryptoKit)
    public init() {
        self.init(transport: DirectTransport(), proofs: DeviceProof())
    }
    #endif

    init(transport: any HTTPTransport, proofs: any ProofProvider, now: @escaping @Sendable () -> Date = { Date() }) {
        http = EnvironmentHTTP(transport: transport, proofs: proofs)
        self.now = now
    }

    func discover(_ url: URL, expected: String? = nil) async throws -> EnvironmentDescriptor {
        let host: EnvironmentDescriptor = try await http.request(.environment, on: url)
        guard host.orchestrationProtocolVersion == OrchestrationV2.version else {
            throw T3Error.unsupportedVersion(host.orchestrationProtocolVersion)
        }
        guard !host.environmentId.isEmpty, !host.label.isEmpty, !host.serverVersion.isEmpty else {
            throw T3Error.invalidResponse
        }
        if let expected, expected != host.environmentId { throw T3Error.environmentChanged }
        return host
    }

    public func inspect(_ link: PairingLink) async throws -> PairingPreview {
        let host = try await discover(link.baseURL)
        let anonymous: SessionState = try await http.request(.session, on: link.baseURL)
        let methods = anonymous.auth.sessionMethods
        let kind: TokenKind
        if host.capabilities.accessTokenRenewal == true && methods.contains(TokenKind.dpop.method) {
            kind = .dpop
        } else if methods.contains(TokenKind.bearer.method) {
            kind = .bearer
        } else {
            throw T3Error.unsupportedAuth
        }
        return PairingPreview(label: host.label, environmentId: host.environmentId,
                              serverVersion: host.serverVersion, kind: kind,
                              separateFileAccess: anonymous.separateFileAccess, link: link)
    }

    public func authorize(_ preview: PairingPreview, access: PairingAccess,
                          tools: DeveloperAccess = DeveloperAccess()) async throws -> AuthorizedConnection {
        // 确认页停留期间，地址可能已转给另一个环境。只向刚刚核对的主机提交。
        let current = try await inspect(preview.link)
        guard current.environmentId == preview.environmentId else { throw T3Error.environmentChanged }
        guard current.kind == preview.kind else { throw T3Error.unsupportedAuth }
        let profile = ConnectionProfile(id: UUID(), baseURL: current.baseURL, environmentId: current.environmentId,
                                        label: current.label, serverVersion: current.serverVersion, requestedAccess: access,
                                        developerAccess: tools == DeveloperAccess() ? nil : tools)
        try Task.checkCancellation()
        let key = current.kind == .dpop ? http.proofs.makeKey() : nil
        let scopes = access.scopes(separateFileAccess: current.separateFileAccess) + tools.scopes
        let response = try await http.exchange(on: current.baseURL, subject: preview.link.consume(), key: key, scopes: scopes)
        var grant = try SessionGrant(profile: profile, response: response, key: key, now: now())
        let state: SessionState
        do {
            state = try await http.request(.session, on: profile.baseURL, using: grant)
        } catch let error as T3Error where error == .network || error == .invalidResponse {
            throw T3Error.exchangeUncertain
        }
        let actual = try state.access(for: grant)
        grant.sessionId = state.sessionId
        return AuthorizedConnection(access: actual, grant: grant)
    }
}
