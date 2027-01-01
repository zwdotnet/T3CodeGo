import Foundation

/// 仅接受当前电脑的端口和相对页面路径。T3 基础路径及授权从不参与网页 URL 构造。
public struct PreviewSite: Equatable, Sendable {
    public let url: URL
    public let origin: String
    let server: Bool

    public init(profile: ConnectionProfile, server: Bool, secure: Bool, port: String, path: String) throws {
        guard !port.isEmpty, port.count <= 5, port.allSatisfy({ $0.isASCII && $0.isNumber }),
              let number = Int(port), (1...65535).contains(number), number != Self.port(profile.baseURL),
              path.utf8.count <= 2048, !path.hasPrefix("//"),
              path.rangeOfCharacter(from: CharacterSet(charactersIn: "\\?#%").union(.controlCharacters)) == nil,
              !path.split(separator: "/").contains(where: { $0 == ".." || $0 == "." }),
              let host = profile.baseURL.host, server || !Self.loopback(host) else { throw T3Error.previewOrigin }
        var parts = URLComponents()
        parts.scheme = secure ? "https" : "http"
        parts.host = server ? "localhost" : host
        if number != (secure ? 443 : 80) { parts.port = number }
        guard let base = parts.url else { throw T3Error.previewOrigin }
        parts.path = path.hasPrefix("/") ? path : "/" + path
        guard let url = parts.url else { throw T3Error.previewOrigin }
        self.url = url
        self.server = server
        origin = base.absoluteString
    }

    private static func loopback(_ host: String) -> Bool {
        let name = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]."))
        return name == "localhost" || name.hasSuffix(".localhost") || name.hasPrefix("127.") ||
            name == "::1" || name == "0.0.0.0" || name == "::" || name.hasPrefix("::ffff:127.")
    }

    static func port(_ url: URL) -> Int { url.port ?? (url.scheme?.lowercased() == "https" ? 443 : 80) }

    public func allows(_ destination: URL?) -> Bool {
        guard let destination, destination.user == nil, destination.password == nil,
              destination.scheme?.lowercased() == url.scheme, destination.host?.lowercased() == url.host?.lowercased(),
              Self.port(destination) == Self.port(url), !destination.absoluteString.contains("\\") else { return false }
        return true
    }

    // 在启用网页前阻断其他来源的子资源。规则仅包含来源，无页面路径或查询参数。
    public var contentRules: String {
        get throws {
            let allowed = "^" + NSRegularExpression.escapedPattern(for: origin) + "/"
            let rules = [["trigger": ["url-filter": ".*"], "action": ["type": "block"]],
                         ["trigger": ["url-filter": allowed], "action": ["type": "ignore-previous-rules"]]]
            return String(decoding: try JSONEncoder().encode(rules), as: UTF8.self)
        }
    }
}

struct PreviewList: AuxiliaryRequest {
    static let method = "preview.list"
    static let permission = RPCPermission.read
    static let rejection = T3Error.previewUnavailable
    let threadId: ThreadID
    struct Answer: AuxiliaryAnswer {
        let sessions: [PreviewSnapshot]
        let serverEpoch: String
        let revision: UInt64
    }
}

struct PreviewOpen: AuxiliaryRequest {
    static let method = "preview.open"
    static let permission = RPCPermission.preview
    static let rejection = T3Error.previewUnavailable
    typealias Answer = PreviewSnapshot
    struct Viewport: Encodable, Sendable { let _tag = "fill" }
    let threadId: ThreadID
    let url: URL
    let runtime = "server"
    let profileId = "incognito"
    let viewport = Viewport()
    let reveal = false
}

struct PreviewSnapshot: AuxiliaryAnswer {
    struct Navigation: Decodable, Sendable {
        let _tag: String
        let url: String?
    }
    let threadId: ThreadID
    let tabId: String
    let runtime: String?
    let profileId: String?
    let navStatus: Navigation

    func tab(for target: ReviewTarget, profile: ConnectionProfile) throws -> PreviewTab {
        guard threadId == target.scope.threadId, target.scope == DeliveryScope(profile: profile, threadId: threadId),
              !tabId.isEmpty, tabId.utf16.count <= 128, runtime == "server" else { throw T3Error.previewGone }
        guard let value = navStatus.url, let url = URL(string: value), let host = url.host?.lowercased(),
              ["http", "https"].contains(url.scheme?.lowercased()), url.user == nil, url.password == nil,
              ["localhost", "127.0.0.1", "::1", "[::1]", profile.baseURL.host?.lowercased()].contains(host),
              PreviewSite.port(url) != PreviewSite.port(profile.baseURL), (1...65535).contains(PreviewSite.port(url)),
              var origin = URLComponents(url: url, resolvingAgainstBaseURL: false) else { throw T3Error.previewOrigin }
        origin.path = ""
        origin.query = nil
        origin.fragment = nil
        origin.host = host
        origin.scheme = url.scheme?.lowercased()
        if origin.port == (origin.scheme == "https" ? 443 : 80) { origin.port = nil }
        guard let address = origin.url else { throw T3Error.previewOrigin }
        return PreviewTab(id: tabId, origin: address.absoluteString, failed: navStatus._tag == "LoadFailed", target: target)
    }
}

public struct PreviewTab: Identifiable, Equatable, Sendable {
    public let id: String
    public let origin: String
    public let failed: Bool
    let target: ReviewTarget
}

struct SubscribePreviews: RPCPayload { static let method = "subscribePreviewEvents" }

struct PreviewEvent: Decodable, Sendable {
    let type: String
    let threadId: ThreadID
    let tabId: String
    let serverEpoch: String
    let revision: UInt64
    let snapshot: PreviewSnapshot?
}

struct PreviewNavigation {
    let tab: PreviewTab
    let epoch: String
    var revision: UInt64

    mutating func apply(_ event: PreviewEvent, profile: ConnectionProfile) throws {
        guard epoch == event.serverEpoch else { throw T3Error.previewGone }
        guard event.threadId == tab.target.scope.threadId, event.tabId == tab.id, event.revision > revision else { return }
        revision = event.revision
        if event.type == "failed" { throw T3Error.previewLoad }
        guard event.type != "closed", let snapshot = event.snapshot, snapshot.tabId == tab.id else { throw T3Error.previewGone }
        let next = try snapshot.tab(for: tab.target, profile: profile)
        guard next.origin == tab.origin else { throw T3Error.previewOrigin }
        if next.failed { throw T3Error.previewLoad }
    }
}

struct PreviewUpgrade: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let url: URL
    var description: String { "T3 预览流" }
    var debugDescription: String { description }

    init(ticket: SocketTicket, grant: SessionGrant, tab: PreviewTab, now: Date) throws {
        let thread = tab.target.scope.threadId
        guard tab.target.scope == DeliveryScope(profile: grant.profile, threadId: thread) else { throw T3Error.threadMismatch }
        try ticket.validate(grant: grant, now: now)
        let url = try Endpoint.previewStream.url(on: grant.profile.baseURL)
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { throw T3Error.invalidLink }
        parts.scheme = url.scheme == "https" ? "wss" : "ws"
        parts.queryItems = [URLQueryItem(name: "threadId", value: thread.rawValue), URLQueryItem(name: "tabId", value: tab.id),
                            URLQueryItem(name: "maxWidth", value: "1600"), URLQueryItem(name: "maxHeight", value: "1200"),
                            URLQueryItem(name: "interactive", value: "false"), URLQueryItem(name: "wsTicket", value: ticket.ticket)]
        parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let address = parts.url, address.host == url.host, address.port == url.port else { throw T3Error.redirect }
        self.url = address
    }
}

struct PreviewMessage: Decodable {
    let type: String
    func check() throws {
        if type == "hostSetup" { throw T3Error.previewSetup }
        if type == "unavailable" { throw T3Error.previewUnavailable }
    }
}

protocol PreviewSocket: Sendable {
    func nextImage() async throws -> Data
    func close()
}

final class PreviewWatch {
    let tab: PreviewTab
    var navigation: PreviewNavigation?
    var pending: [PreviewEvent] = []
    var channel: (any PreviewSocket)?
    var failure: T3Error?

    init(_ tab: PreviewTab) { self.tab = tab }

    func stop(_ error: T3Error) {
        if failure == nil { failure = error }
        channel?.close()
    }

    func receive(_ changes: [PreviewEvent], profile: ConnectionProfile) throws {
        for change in changes where change.threadId == tab.target.scope.threadId && change.tabId == tab.id {
            if navigation == nil {
                guard pending.count < 128 else { throw T3Error.previewGone }
                pending.append(change)
            } else {
                try navigation?.apply(change, profile: profile)
            }
        }
    }
}
