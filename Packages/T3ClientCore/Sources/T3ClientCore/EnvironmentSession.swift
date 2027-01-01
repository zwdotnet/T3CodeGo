import Foundation

/// 一个实例只服务一代已选择的连接。切换后关闭实例，旧请求无法写回新会话。
public actor EnvironmentSession {
    public nonisolated let profile: ConnectionProfile
    private let vault: any CredentialVault
    private let service: T3Service
    private var grant: SessionGrant?
    private var renewal: Task<SessionGrant, Error>?
    private var closed = false

    public init(profile: ConnectionProfile, vault: any CredentialVault, service: T3Service) {
        self.profile = profile
        self.vault = vault
        self.service = service
    }

    public func close() {
        closed = true
        renewal?.cancel()
        renewal = nil
        grant = nil
    }

    public func shell() async throws -> RemoteShell {
        let (snapshot, access): (ShellSnapshot, SessionAccess) = try await read(.shell)
        return RemoteShell(snapshot: snapshot, access: access)
    }

    public func thread(_ thread: ThreadListing) async throws -> (snapshot: ThreadBoundedSnapshot, access: SessionAccess) {
        let (snapshot, access): (ThreadBoundedSnapshot, SessionAccess) = try await read(.bounded(thread.id))
        guard snapshot.projection.thread.id == thread.id,
              snapshot.projection.thread.projectId == thread.projectId else { throw T3Error.threadMismatch }
        return (snapshot, access)
    }

    /// 首窗截断目标时才读取详情。详情可以没有分页字段。
    func detail(_ thread: ThreadListing) async throws -> (snapshot: ThreadBoundedSnapshot, access: SessionAccess) {
        let (detail, access): (ThreadDetail, SessionAccess) = try await read(.detail(thread.id))
        let snapshot = detail.snapshot
        guard snapshot.projection.thread.id == thread.id,
              snapshot.projection.thread.projectId == thread.projectId else { throw T3Error.threadMismatch }
        return (snapshot, access)
    }

    private struct ThreadDetail: Decodable {
        let snapshot: ThreadBoundedSnapshot

        init(from decoder: Decoder) throws {
            snapshot = try ThreadBoundedSnapshot(from: decoder, stream: true)
        }
    }

    func history(_ request: HistoryRequest) async throws -> (page: ThreadHistoryPage, access: SessionAccess) {
        try await read(.history(request.threadId, request.cursor))
    }

    func upgrade() async throws -> SocketUpgrade {
        let (ticket, access): (SocketTicket, SessionAccess) = try await read(.ticket)
        try checkActive()
        guard let grant else { throw T3Error.sessionExpired }
        return try SocketUpgrade(ticket: ticket, grant: grant, access: access, service: service)
    }

    func currentAccess() async throws -> SessionAccess {
        let (_, access): (SessionState, SessionAccess) = try await read(.session)
        return access
    }

    func previewUpgrade(_ tab: PreviewTab) async throws -> (PreviewUpgrade, SessionAccess) {
        let (ticket, access): (SocketTicket, SessionAccess) = try await read(.mediaTicket)
        try checkActive()
        guard let grant else { throw T3Error.sessionExpired }
        guard access.serverBrowser else { throw T3Error.previewUnavailable }
        return try (PreviewUpgrade(ticket: ticket, grant: grant, tab: tab, now: service.now()), access)
    }

    private func checkActive() throws {
        try Task.checkCancellation()
        if closed { throw CancellationError() }
    }

    private func read<T: Decodable>(_ endpoint: Endpoint) async throws -> (T, SessionAccess) {
        try checkActive()
        let host = try await service.discover(profile.baseURL, expected: profile.environmentId)
        try checkActive()
        let saved = try grant ?? SessionGrant.restore(for: profile, from: vault)
        grant = saved
        let renewable = host.capabilities.accessTokenRenewal == true && saved.kind == .dpop
        if renewable && (service.now() >= saved.renewalDate || renewal != nil) {
            let fresh = try await renew(saved)
            return try await load(endpoint, using: fresh, host: host)
        }
        guard service.now() < saved.expiresAt else { throw T3Error.sessionExpired }
        do {
            return try await load(endpoint, using: saved, host: host)
        } catch T3Error.sessionExpired where renewable {
            let fresh = try await renew(saved)
            return try await load(endpoint, using: fresh, host: host)
        }
    }

    private func load<T: Decodable>(_ endpoint: Endpoint, using active: SessionGrant,
                                    host: EnvironmentDescriptor) async throws -> (T, SessionAccess) {
        try checkActive()
        let state: SessionState = try await service.http.request(.session, on: profile.baseURL, using: active)
        var access = try state.access(for: active)
        access.serverBrowser = host.capabilities.serverBrowser == true
        if access.canOperate, host.capabilities.attachmentUploads == true {
            access.uploads = UploadLimits(images: true, files: host.capabilities.fileAttachments?.maxUploadBytes,
                                         questions: host.capabilities.questionAttachments == true)
        }
        try checkActive()
        if endpoint == .session, let value = state as? T { return (value, access) }
        let value: T = try await service.http.request(endpoint, on: profile.baseURL, using: active)
        try checkActive()
        return (value, access)
    }

    private func renew(_ previous: SessionGrant) async throws -> SessionGrant {
        try checkActive()
        if let current = grant, current.token != previous.token || current.expiresAt != previous.expiresAt {
            return current
        }
        if let renewal { return try await renewal.value }
        let task = Task { try await self.replaceGrant(previous) }
        renewal = task
        defer { renewal = nil }
        return try await task.value
    }

    private func replaceGrant(_ previous: SessionGrant) async throws -> SessionGrant {
        try checkActive()
        guard let key = previous.deviceKey else { throw T3Error.sessionExpired }
        let result = try await service.http.exchange(on: profile.baseURL, subject: previous.token, key: key, scopes: nil)
        try checkActive()
        var replacement = try SessionGrant(profile: profile, response: result, key: key, now: service.now())
        replacement.sessionId = previous.sessionId
        let state: SessionState = try await service.http.request(.session, on: profile.baseURL, using: replacement)
        _ = try state.access(for: replacement)
        replacement.sessionId = state.sessionId
        try checkActive()
        try replacement.persist(in: vault)
        grant = replacement
        return replacement
    }
}
