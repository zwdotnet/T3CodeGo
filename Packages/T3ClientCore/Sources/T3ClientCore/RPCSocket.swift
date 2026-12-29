import Foundation

struct SocketTicket: Decodable, Sendable {
    let ticket: String
    let expiresAt: String
}

/// HTTP 签发证明绑定会话，升级证明绑定刚签发的票据。
struct SocketUpgrade: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let url: URL
    let access: SessionAccess
    var description: String { "T3 WebSocket" }
    var debugDescription: String { description }

    init(ticket: SocketTicket, grant: SessionGrant, access: SessionAccess, service: T3Service) throws {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard !ticket.ticket.isEmpty, ticket.ticket != grant.token,
              let expires = formatter.date(from: ticket.expiresAt) ?? ISO8601DateFormatter().date(from: ticket.expiresAt)
        else { throw T3Error.invalidResponse }
        guard expires > service.now() else { throw T3Error.ticketExpired }
        let target = try Endpoint.socket.url(on: grant.profile.baseURL)
        guard var parts = URLComponents(url: target, resolvingAgainstBaseURL: false) else { throw T3Error.invalidLink }
        parts.scheme = target.scheme == "https" ? "wss" : "ws"
        var query = [URLQueryItem(name: "orchestrationProtocol", value: String(OrchestrationV2.version)),
                     URLQueryItem(name: "wsTicket", value: ticket.ticket)]
        if let key = grant.deviceKey {
            let proof = try service.http.proofs.sign(method: "GET", url: target, key: key, accessToken: ticket.ticket)
            query.append(URLQueryItem(name: "dpop", value: proof))
        }
        parts.queryItems = query
        parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = parts.url, url.host == target.host, url.port == target.port else { throw T3Error.redirect }
        self.url = url
        self.access = access
    }
}

protocol RPCSocket: Sendable {
    func send(_ data: Data) async throws
    func receive() async throws -> Data
    func close()
}

#if canImport(Darwin)
final class NativeSocket: RPCSocket {
    private let session: URLSession
    private let task: URLSessionWebSocketTask

    init(_ upgrade: SocketUpgrade) {
        let config = DirectTransport.configuration()
        config.timeoutIntervalForResource = 7 * 24 * 60 * 60
        session = URLSession(configuration: config, delegate: DirectTransport(), delegateQueue: nil)
        task = session.webSocketTask(with: upgrade.url)
        task.maximumMessageSize = 32 * 1024 * 1024
        task.resume()
    }

    func send(_ data: Data) async throws {
        try await task.send(.string(String(decoding: data, as: UTF8.self)))
    }

    func receive() async throws -> Data {
        switch try await task.receive() {
        case .data(let data): return data
        case .string(let string): return Data(string.utf8)
        @unknown default: throw T3Error.liveProtocol
        }
    }

    func close() {
        task.cancel(with: .goingAway, reason: nil)
        session.invalidateAndCancel()
    }
}
#endif
