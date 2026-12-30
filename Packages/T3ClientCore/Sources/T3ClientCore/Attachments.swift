import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct UploadLimits: Equatable, Sendable {
    public let images: Bool
    public let files: UInt64?
    public let questions: Bool
    public static let imageBytes: UInt64 = 10 * 1024 * 1024
    public static let imageTypes = ["image/png", "image/jpeg", "image/gif", "image/webp"]

    public init(images: Bool = false, files: UInt64? = nil, questions: Bool = false) {
        self.images = images
        self.files = files.map { min($0, 2_147_483_648) }
        self.questions = questions
    }

    public func validate(_ upload: AttachmentUpload, with attachments: [MessageDispatch.Attachment] = []) throws {
        guard upload.sizeBytes > 0, !upload.name.isEmpty, upload.name.utf16.count <= 255,
              !upload.mimeType.isEmpty, upload.mimeType.utf16.count <= 100,
              !upload.mimeType.contains(where: \.isNewline) else { throw T3Error.attachmentUnsupported }
        switch upload.type {
        case .image:
            guard images, Self.imageTypes.contains(upload.mimeType) else { throw T3Error.attachmentUnsupported }
            guard upload.sizeBytes <= Self.imageBytes else { throw T3Error.attachmentLimit }
        case .file:
            guard let files else { throw T3Error.attachmentUnsupported }
            guard upload.sizeBytes <= files else { throw T3Error.attachmentLimit }
        }
        guard attachments.count < 100 else { throw T3Error.attachmentLimit }
        var remaining: UInt64 = 80 * 1024 * 1024
        for item in attachments where item.type == .image || Self.imageTypes.contains(item.mimeType) {
            guard item.sizeBytes <= remaining else { throw T3Error.attachmentLimit }
            remaining -= item.sizeBytes
        }
        if Self.imageTypes.contains(upload.mimeType), upload.sizeBytes > remaining { throw T3Error.attachmentLimit }
    }

    func verify(_ attachments: [MessageDispatch.Attachment]) throws {
        var checked: [MessageDispatch.Attachment] = []
        for item in attachments {
            guard AttachmentTicket.validID(item.id), !checked.contains(where: { $0.id == item.id }) else {
                throw T3Error.attachmentExpired
            }
            try validate(AttachmentUpload(type: item.type, name: item.name, mimeType: item.mimeType,
                                          sizeBytes: item.sizeBytes), with: checked)
            checked.append(item)
        }
    }
}

public struct AttachmentUpload: RPCPayload, Equatable {
    public static let method = "attachments.createUploadUrl"
    public let type: MessageDispatch.Attachment.Kind
    public let name: String
    public let mimeType: String
    public let sizeBytes: UInt64

    public init(type: MessageDispatch.Attachment.Kind, name: String, mimeType: String, sizeBytes: UInt64) {
        self.type = type
        self.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        self.mimeType = mimeType.lowercased()
        self.sizeBytes = sizeBytes
    }
}

struct ReadAttachment: RPCPayload {
    static let method = "assets.createUrl"
    struct Resource: Encodable, Sendable {
        let _tag = "attachment"
        let attachmentId: String
        let fileName: String
        let mimeType: String?
        let disposition = "attachment"
    }
    let resource: Resource
}

/// 票据仅本次传输有效。只拼接固定的同源路由，拒绝重定向和可改变路径的编码。
struct AttachmentTicket: Decodable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let attachmentId: String?
    let relativeUrl: String
    let expiresAt: Double
    var description: String { "临时附件地址" }
    var debugDescription: String { description }

    static func validID(_ id: String) -> Bool {
        (1...128).contains(id.utf8.count) && id.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }
    }

    func url(on base: URL, uploading: Bool, now: Date) throws -> URL {
        guard expiresAt > now.timeIntervalSince1970 * 1000 else { throw T3Error.attachmentExpired }
        let prefix = uploading ? "/api/attachments/upload/" : "/api/assets/"
        guard relativeUrl.utf8.count <= (uploading ? 4096 : 16384), relativeUrl.hasPrefix(prefix),
              var parts = URLComponents(url: base, resolvingAgainstBaseURL: false),
              try PairingLink.canonicalBase(parts) == base else { throw T3Error.redirect }
        let segments = relativeUrl.dropFirst(prefix.count).split(separator: "/", omittingEmptySubsequences: false)
        guard segments.count == (uploading ? 1 : 2), let token = segments.first, !token.isEmpty,
              token != ".", token != "..", token.allSatisfy({
                  $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0))
              }) else { throw T3Error.redirect }
        parts.percentEncodedPath += prefix + token
        if !uploading {
            let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
            guard let name = segments.last?.removingPercentEncoding, !name.isEmpty, name != ".", name != "..",
                  !name.contains("/"), !name.contains("\\"), !name.contains("%"),
                  let encoded = name.addingPercentEncoding(withAllowedCharacters: allowed) else { throw T3Error.redirect }
            parts.percentEncodedPath += "/" + encoded
        }
        guard let url = parts.url, url.scheme == base.scheme, url.host == base.host, url.port == base.port else {
            throw T3Error.redirect
        }
        return url
    }
}

#if canImport(Darwin)
/// 票据已由会话签发，数据请求只带票据。磁盘文件流式传输，避免整份文件装入内存。
enum AttachmentTransfer {
    private static let session: URLSession = {
        let configuration = DirectTransport.configuration()
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 3600
        return URLSession(configuration: configuration, delegate: DirectTransport(), delegateQueue: nil)
    }()

    private static func validate(_ response: URLResponse, url: URL, status: Int) throws {
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else { throw T3Error.invalidResponse }
        guard response.url == url, !(300..<400).contains(http.statusCode) else { throw T3Error.redirect }
        switch http.statusCode {
        case status: return
        case 401, 403, 404, 410: throw T3Error.attachmentExpired
        case 413: throw T3Error.attachmentLimit
        default: throw T3Error.server(http.statusCode)
        }
    }

    static func upload(_ file: URL, info: AttachmentUpload, ticket: AttachmentTicket,
                       base: URL) async throws -> MessageDispatch.Attachment {
        guard let id = ticket.attachmentId, AttachmentTicket.validID(id), file.isFileURL,
              let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              UInt64(size) == info.sizeBytes else { throw T3Error.invalidResponse }
        let url = try ticket.url(on: base, uploading: true, now: Date())
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.setValue(String(size), forHTTPHeaderField: "Content-Length")
        let (_, response) = try await session.upload(for: request, fromFile: file)
        try validate(response, url: url, status: 204)
        return MessageDispatch.Attachment(type: info.type, id: id, name: info.name, mimeType: info.mimeType,
                                          sizeBytes: info.sizeBytes)
    }

    static func download(_ ticket: AttachmentTicket, base: URL) async throws -> URL {
        let url = try ticket.url(on: base, uploading: false, now: Date())
        let (local, response) = try await session.download(from: url)
        do {
            try validate(response, url: url, status: 200)
            return local
        } catch {
            try? FileManager.default.removeItem(at: local)
            throw error
        }
    }
}
#endif
