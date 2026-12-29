import Foundation

/// 链接中的一次性凭据只在内存中存在。所有预检共享同一个领取状态。
public final class PairingLink: @unchecked Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let baseURL: URL
    public var description: String { baseURL.absoluteString }
    public var debugDescription: String { description }
    private let lock = NSLock()
    private var token: String?

    public init(_ input: String) throws {
        let raw = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard raw.utf8.count <= 16_384, let parts = URLComponents(string: raw) else {
            throw T3Error.invalidLink
        }
        let direct: URLComponents
        if parts.scheme?.lowercased() == "t3code" {
            guard parts.host?.lowercased() == "pair", parts.path.isEmpty || parts.path == "/",
                  parts.user == nil, parts.password == nil, parts.port == nil, parts.fragment == nil,
                  let wrapped = Self.singleField("pairingUrl", in: parts.percentEncodedQuery),
                  let inner = URLComponents(string: wrapped) else { throw T3Error.invalidLink }
            direct = inner
        } else {
            direct = parts
        }
        guard let value = Self.singleField("token", in: direct.percentEncodedFragment),
              !value.isEmpty, value.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              value.rangeOfCharacter(from: .controlCharacters) == nil else { throw T3Error.invalidLink }
        var base = direct
        if base.percentEncodedPath.hasSuffix("/pair/") { base.percentEncodedPath.removeLast() }
        guard base.percentEncodedPath.hasSuffix("/pair") else { throw T3Error.invalidLink }
        base.percentEncodedPath.removeLast(5)
        base.query = nil
        base.fragment = nil
        baseURL = try Self.canonicalBase(base)
        token = value
    }

    private static func singleField(_ key: String, in source: String?) -> String? {
        guard let source else { return nil }
        var value: String?
        for entry in source.split(separator: "&") {
            let pair = entry.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.first?.removingPercentEncoding == key else { continue }
            guard value == nil, pair.count == 2,
                  let decoded = pair[1].replacingOccurrences(of: "+", with: " ").removingPercentEncoding else { return nil }
            value = decoded
        }
        return value
    }

    /// 基础路径属于连接身份。拒绝代理可能再次解码成分隔符或父目录的路径。
    static func canonicalBase(_ parts: URLComponents) throws -> URL {
        guard let scheme = parts.scheme?.lowercased(), ["https", "http"].contains(scheme),
              let host = parts.host?.lowercased(), !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              !host.contains("%"), !host.contains("\\"),
              let raw = parts.string, let separator = raw.range(of: "://") else { throw T3Error.invalidLink }
        let authority = raw[separator.upperBound...].prefix { $0 != "/" }
        guard !authority.contains("%"), !authority.hasSuffix(":"), !authority.contains("\\") else {
            throw T3Error.invalidLink
        }
        let defaultPort = scheme == "https" ? 443 : 80
        guard (1...65535).contains(parts.port ?? defaultPort) else { throw T3Error.invalidLink }
        let path = parts.percentEncodedPath
        guard !path.contains("//"), !path.hasSuffix("/") else { throw T3Error.invalidLink }
        for component in path.split(separator: "/") {
            guard let decoded = component.removingPercentEncoding, decoded != ".", decoded != "..",
                  decoded.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\%?#").union(.controlCharacters)) == nil
            else { throw T3Error.invalidLink }
        }
        var cleaned = parts
        cleaned.scheme = scheme
        cleaned.host = host
        if parts.port == defaultPort { cleaned.port = nil }
        guard let url = cleaned.url, url.host != nil else { throw T3Error.invalidLink }
        return url
    }

    func consume() throws -> String {
        lock.lock()
        defer { lock.unlock() }
        guard let value = token else { throw T3Error.pairingConsumed }
        token = nil
        return value
    }
}
