import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Network)
import Network
#endif

protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

/// 每一次授权只对最初构造的 URL 有效，重定向交由调用方显式处理。
final class DirectTransport: NSObject, URLSessionTaskDelegate, HTTPTransport {
    static func configuration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.httpCookieAcceptPolicy = .never
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 40
        return config
    }

    private static let session = URLSession(configuration: configuration(), delegate: DirectTransport(), delegateQueue: nil)

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await Self.session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw T3Error.invalidResponse }
        return (data, http)
    }
}

enum Endpoint: Equatable {
    case environment, session, exchange, shell, bounded(ThreadID), detail(ThreadID)
    case ticket, socket, mediaTicket, previewStream, history(ThreadID, String)

    func url(on base: URL) throws -> URL {
        guard var parts = URLComponents(url: base, resolvingAgainstBaseURL: false),
              try PairingLink.canonicalBase(parts).absoluteString == base.absoluteString else {
            throw T3Error.invalidLink
        }
        let path: String
        switch self {
        case .environment: path = "/.well-known/t3/environment"
        case .session: path = "/api/auth/session"
        case .exchange: path = "/oauth/token"
        case .shell: path = "/api/orchestration/shell"
        case .ticket: path = "/api/auth/websocket-ticket/rpc"
        case .mediaTicket: path = "/api/auth/websocket-ticket/media"
        case .previewStream: path = "/api/preview-stream/ws"
        case .socket: path = "/ws"
        case .bounded(let id), .history(let id, _), .detail(let id):
            let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
            guard id.rawValue != ".", id.rawValue != "..",
                  let segment = id.rawValue.addingPercentEncoding(withAllowedCharacters: allowed) else {
                throw T3Error.threadMismatch
            }
            let root = "/api/orchestration/threads/" + segment
            if case .history(_, let cursor) = self {
                guard let encoded = cursor.addingPercentEncoding(withAllowedCharacters: allowed), !encoded.isEmpty else {
                    throw T3Error.historyBoundary
                }
                path = root + "/history"
                parts.percentEncodedQuery = "cursor=" + encoded + "&view=conversation"
            } else if case .detail = self {
                path = root
            } else {
                path = root + "/bounded"
            }
        }
        parts.percentEncodedPath += path
        guard let url = parts.url, url.scheme == base.scheme, url.host == base.host, url.port == base.port else {
            throw T3Error.redirect
        }
        return url
    }
}

private struct FailureResponse: Decodable {
    let reason: String?
    let credentialFailureReason: String?
    let dpopFailureReason: String?
}

struct EnvironmentHTTP: Sendable {
    let transport: any HTTPTransport
    let proofs: any ProofProvider

    func request<T: Decodable>(_ endpoint: Endpoint, on base: URL, using grant: SessionGrant? = nil) async throws -> T {
        let url = try endpoint.url(on: base)
        var request = URLRequest(url: url)
        let method = endpoint == .ticket || endpoint == .mediaTicket ? "POST" : "GET"
        request.httpMethod = method
        if let grant {
            guard grant.profile.baseURL == base else { throw T3Error.environmentChanged }
            request.setValue(grant.kind.rawValue + " " + grant.token, forHTTPHeaderField: "Authorization")
            if let key = grant.deviceKey {
                let proof = try proofs.sign(method: method, url: url, key: key, accessToken: grant.token)
                request.setValue(proof, forHTTPHeaderField: "DPoP")
            }
        }
        switch endpoint {
        case .shell, .bounded, .detail, .history:
            guard grant != nil else { throw T3Error.sessionExpired }
            request.setValue(String(OrchestrationV2.version), forHTTPHeaderField: OrchestrationV2.versionHeader)
        case .ticket, .mediaTicket:
            guard grant != nil else { throw T3Error.sessionExpired }
        case .exchange, .socket, .previewStream: throw T3Error.invalidLink
        case .environment, .session: break
        }
        return try await execute(request)
    }

    func exchange(on base: URL, subject: String, key: Data?, scopes: [String]?) async throws -> TokenResponse {
        let url = try Endpoint.exchange.url(on: base)
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        if let key {
            let proof = try proofs.sign(method: "POST", url: url, key: key, accessToken: nil)
            request.setValue(proof, forHTTPHeaderField: "DPoP")
        }
        var fields = [
            ("grant_type", "urn:ietf:params:oauth:grant-type:token-exchange"),
            ("subject_token", subject),
            ("subject_token_type", scopes == nil ? TokenResponse.accessType : "urn:t3:params:oauth:token-type:environment-bootstrap"),
            ("requested_token_type", TokenResponse.accessType),
            ("client_device_type", "mobile"), ("client_label", "T3CodeGo"), ("client_os", "iOS")
        ]
        // 续期沿用该会话的授权。服务器会拒绝包含 scope 的续期表单。
        if let scopes { fields.append(("scope", scopes.joined(separator: " "))) }
        let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._*")
        let form = try fields.map { field, value -> String in
            guard let encoded = value.addingPercentEncoding(withAllowedCharacters: safe) else { throw T3Error.invalidLink }
            return field + "=" + encoded.replacingOccurrences(of: "%20", with: "+")
        }
        request.httpBody = Data(form.joined(separator: "&").utf8)
        do {
            return try await execute(request)
        } catch let error as T3Error where scopes != nil {
            switch error {
            case .sessionExpired, .sessionRevoked: throw T3Error.pairingExpired
            case .invalidResponse, .network, .server: throw T3Error.exchangeUncertain
            default: throw error
            }
        }
    }

    private func execute<T: Decodable>(_ request: URLRequest) async throws -> T {
        try Task.checkCancellation()
        let result: (Data, HTTPURLResponse)
        do {
            result = try await transport.send(request)
        } catch let error as T3Error {
            throw error
        } catch let error as URLError {
            if error.code == .cancelled { throw CancellationError() }
            #if canImport(Network)
            if error.userInfo.values.contains(where: { ($0 as? NWPath)?.unsatisfiedReason == .localNetworkDenied }) ||
                error.userInfo.values.contains(where: { String(describing: $0).localizedCaseInsensitiveContains("local network prohibited") }) {
                throw T3Error.localNetworkDenied
            }
            #endif
            switch error.code {
            case .appTransportSecurityRequiresSecureConnection, .secureConnectionFailed,
                 .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateHasUnknownRoot:
                throw T3Error.transportSecurity
            default: throw T3Error.network
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw T3Error.network
        }
        try Task.checkCancellation()
        let (data, response) = result
        guard response.url == request.url, !(300..<400).contains(response.statusCode) else { throw T3Error.redirect }
        guard (200..<300).contains(response.statusCode) else {
            let problem = try? JSONDecoder().decode(FailureResponse.self, from: data)
            if problem?.dpopFailureReason != nil { throw T3Error.proofRejected }
            if problem?.credentialFailureReason == "session_revoked" { throw T3Error.sessionRevoked }
            if problem?.reason == "scope_not_granted" || problem?.reason == "invalid_scope" { throw T3Error.readDenied }
            switch response.statusCode {
            case 401: throw T3Error.sessionExpired
            case 403: throw T3Error.readDenied
            case 404 where request.url?.path.hasSuffix("/bounded") == true: throw T3Error.threadUnavailable
            default: throw T3Error.server(response.statusCode)
            }
        }
        do { return try JSONDecoder().decode(T.self, from: data) }
        catch { throw T3Error.invalidResponse }
    }
}
