import Foundation

struct SocketTicket: Decodable, Sendable {
    let ticket: String
    let expiresAt: String

    func validate(grant: SessionGrant, now: Date) throws {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard !ticket.isEmpty, ticket != grant.token,
              let expires = formatter.date(from: expiresAt) ?? ISO8601DateFormatter().date(from: expiresAt)
        else { throw T3Error.invalidResponse }
        guard expires > now else { throw T3Error.ticketExpired }
    }
}

/// HTTP 签发证明绑定会话，升级证明绑定刚签发的票据。
struct SocketUpgrade: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let url: URL
    let access: SessionAccess
    var description: String { "T3 WebSocket" }
    var debugDescription: String { description }

    init(ticket: SocketTicket, grant: SessionGrant, access: SessionAccess, service: T3Service) throws {
        try ticket.validate(grant: grant, now: service.now())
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
final class NativeSocket: RPCSocket, PreviewSocket {
    private let session: URLSession
    private let task: URLSessionWebSocketTask

    convenience init(_ upgrade: SocketUpgrade) { self.init(url: upgrade.url) }

    init(url: URL) {
        let config = DirectTransport.configuration()
        config.timeoutIntervalForResource = 7 * 24 * 60 * 60
        session = URLSession(configuration: config, delegate: DirectTransport(), delegateQueue: nil)
        task = session.webSocketTask(with: url)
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

    func nextImage() async throws -> Data {
        do {
            while true {
                try Task.checkCancellation()
                switch try await task.receive() {
                case .data(let frame):
                    try await task.send(.string(#"{"type":"ack"}"#))
                    if frame.isEmpty { continue }
                    guard frame.count <= 8 * 1024 * 1024, frame.starts(with: [0xff, 0xd8]) else { throw T3Error.previewLoad }
                    return frame
                case .string(let message):
                    try JSONDecoder().decode(PreviewMessage.self, from: Data(message.utf8)).check()
                @unknown default: throw T3Error.previewUnavailable
                }
            }
        } catch let error as T3Error { throw error }
        catch {
            switch task.closeCode.rawValue {
            case 4404: throw T3Error.previewGone
            case 1008, 4401: throw T3Error.sessionExpired
            case 4500: throw T3Error.previewUnavailable
            case 4503: throw T3Error.previewSetup
            default: throw T3Error.network
            }
        }
    }

    func close() {
        task.cancel(with: .goingAway, reason: nil)
        session.invalidateAndCancel()
    }
}
#endif
