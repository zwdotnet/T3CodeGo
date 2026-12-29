import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(CryptoKit)
import CryptoKit
#endif
import XCTest
@testable import T3ClientCore

final class M1Tests: XCTestCase {
    private let host = TestHost()
    private let vault = TestVault()
    private let address = "https://desktop.example/office/pair"

    private func service(at time: TimeInterval = 100) -> T3Service {
        T3Service(transport: host, proofs: TestProofs(), now: { Date(timeIntervalSince1970: time) })
    }

    private func offer() async throws -> PairingPreview {
        let link = try PairingLink(address + "#token=" + UUID().uuidString)
        return try await service().inspect(link)
    }

    private func expect(_ expected: T3Error, _ operation: () async throws -> Void,
                        file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await operation()
            XCTFail("缺少预期错误", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? T3Error, expected, file: file, line: line)
        }
    }

    func testPairingPreflightAndSingleExchange() async throws {
        let escaped = try XCTUnwrap("left+middle&=right".addingPercentEncoding(withAllowedCharacters: .alphanumerics))
        let direct = "https://DESKTOP.example:443/office/pair?discard=1#token=" + escaped
        let wrapper = "t3code://pair?pairingUrl=" + (direct.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")
        let link = try PairingLink(wrapper)
        XCTAssertEqual(link.baseURL.absoluteString, "https://desktop.example/office")
        XCTAssertEqual(try PairingLink(direct).baseURL, link.baseURL)
        XCTAssertEqual(String(reflecting: link), link.baseURL.absoluteString)
        for bad in ["file:///pair#token=x", "https://user@host/pair#token=x", "http://host:0/pair#token=x",
                    "http://host:65536/pair#token=x", "http://host/../pair#token=x", "http://host/pair?token=x",
                    "http://host/a%2Fb/pair#token=x", "http://host/pair#token=x&token=y"] {
            XCTAssertThrowsError(try PairingLink(bad))
        }
        let first = try await service().inspect(link)
        let second = try await service().inspect(link)
        let before = await host.counts
        XCTAssertEqual(before.exchanges, 0)
        XCTAssertEqual(before.authorized, 0)
        let result = try await service().authorize(second, access: .readOnly)
        XCTAssertFalse(result.access.canOperate)
        XCTAssertNil(try vault.read(for: result.profile.id))
        await expect(.pairingConsumed) { _ = try await self.service().authorize(first, access: .readOnly) }
        let after = await host.counts
        XCTAssertEqual(after.exchanges, 1)
        XCTAssertTrue(after.formEscaped)
    }

    func testOriginEnvironmentAndVersionChecksPrecedeCredentials() async throws {
        let preview = try await offer()
        let saved = try await service().authorize(preview, access: .readOnly)
        try saved.persist(in: vault)
        let session = EnvironmentSession(profile: saved.profile, vault: vault, service: service())
        let start = await host.counts
        for (mode, error) in [(TestHost.Mode.newHost, T3Error.environmentChanged), (.redirect, .redirect),
                              (.otherPort, .redirect), (.missingVersion, .unsupportedVersion(nil)),
                              (.blocked, .localNetworkDenied)] {
            await host.set(mode)
            await expect(error) { _ = try await session.shell() }
        }
        let end = await host.counts
        XCTAssertEqual(start.authorized, end.authorized)
        XCTAssertEqual(end.shells, 0)
        XCTAssertEqual(end.exchanges, 1)
    }

    func testDeviceGrantRenewsOnceAndRejectsProofFailure() async throws {
        await host.set(.device)
        let proposal = try await offer()
        XCTAssertEqual(proposal.kind, .dpop)
        let pairing = try await service().authorize(proposal, access: .interactive)
        try pairing.persist(in: vault)
        let session = EnvironmentSession(profile: pairing.profile, vault: vault, service: service(at: 158))
        async let first = session.shell()
        async let second = session.shell()
        let result = try await (first, second)
        XCTAssertTrue(result.0.access.canOperate && result.1.access.canOperate)
        await host.set(.proofError)
        await expect(.proofRejected) { _ = try await session.shell() }
        let calls = await host.counts
        XCTAssertEqual(calls.renewals, 1)
        XCTAssertEqual(calls.exchanges, 1)
        XCTAssertEqual(calls.shells, 2)
    }

    func testLostExchangeAndFailedKeychainCommitPreserveOtherSession() async throws {
        let initial = try await offer()
        await host.set(.lost)
        await expect(.exchangeUncertain) { _ = try await self.service().authorize(initial, access: .readOnly) }
        await expect(.pairingConsumed) { _ = try await self.service().authorize(initial, access: .readOnly) }
        let calls = await host.counts
        XCTAssertEqual(calls.exchanges, 1)
        await host.set(.expiredLink)
        let expired = try await offer()
        await expect(.pairingExpired) { _ = try await self.service().authorize(expired, access: .readOnly) }
        await host.set(.device)
        let old = try await service().authorize(offer(), access: .readOnly)
        try old.persist(in: vault)
        let original = try vault.read(for: old.profile.id)
        let fresh = try await service().authorize(offer(), access: .readOnly)
        vault.rejectWrites()
        XCTAssertThrowsError(try fresh.persist(in: vault))
        XCTAssertNil(try vault.read(for: fresh.profile.id))
        let session = EnvironmentSession(profile: old.profile, vault: vault, service: service(at: 158))
        await expect(.keychain) { _ = try await session.shell() }
        XCTAssertEqual(try vault.read(for: old.profile.id), original)
        await session.close()
        try vault.remove(for: old.profile.id)
        do {
            _ = try await session.shell()
            XCTFail("关闭后仍能读取")
        } catch is CancellationError {}
        XCTAssertNil(try vault.read(for: old.profile.id))
    }

    func testAnonymousAndEmptyPermissionsGrantNothing() async throws {
        let result = try await service().authorize(offer(), access: .interactive)
        XCTAssertEqual(result.access.kind, .bearer)
        XCTAssertFalse(result.access.canOperate)
        try result.persist(in: vault)
        let session = EnvironmentSession(profile: result.profile, vault: vault, service: service())
        await host.set(.anonymous)
        await expect(.sessionExpired) { _ = try await session.shell() }
        await host.set(.denied)
        await expect(.readDenied) { _ = try await session.shell() }
        await host.set(.differentSession)
        await expect(.sessionChanged) { _ = try await session.shell() }
        let denied = await host.counts
        XCTAssertEqual(denied.shells, 0)
        await host.set(.legacy)
        let allowed = try await session.shell()
        XCTAssertTrue(allowed.access.canOperate)
    }

    func testReadOnlyShellAndBoundedThreadByID() async throws {
        let result = try await service().authorize(offer(), access: .readOnly)
        try result.persist(in: vault)
        let session = EnvironmentSession(profile: result.profile, vault: vault, service: service())
        let shell = try await session.shell().snapshot
        XCTAssertEqual(shell.snapshotSequence, 88)
        XCTAssertEqual(shell.projects.map(\.title), ["same", "same", "empty"])
        XCTAssertEqual(shell.threads.first?.title, shell.archivedThreads.first?.title)
        let archived = try XCTUnwrap(shell.archivedThreads.first)
        XCTAssertEqual(shell.thread(archived.id)?.projectId.rawValue, "p2")
        let (window, access) = try await session.thread(archived)
        XCTAssertFalse(access.canOperate)
        XCTAssertEqual(window.snapshotSequence, 5)
        XCTAssertEqual(window.projection.readingItems.map(\.text), ["Read files", "**done**", "Updated"])
        XCTAssertEqual(window.projection.readingItems.last?.kind, .notice)
        await host.set(.wrongThread)
        await expect(.threadMismatch) { _ = try await session.thread(archived) }
    }

    func testKeychainBindingIncludesConnectionAndBasePath() async throws {
        let paired = try await service().authorize(offer(), access: .readOnly)
        try paired.persist(in: vault)
        let saved = paired.profile
        let changed = ConnectionProfile(id: saved.id, baseURL: try XCTUnwrap(URL(string: "https://desktop.example/elsewhere")),
                                        environmentId: saved.environmentId, label: saved.label,
                                        serverVersion: saved.serverVersion, requestedAccess: saved.requestedAccess)
        XCTAssertThrowsError(try SessionGrant.restore(for: changed, from: vault)) {
            XCTAssertEqual($0 as? T3Error, .sessionChanged)
        }
        let unusual = try XCTUnwrap(ThreadID("id/a?#"))
        let endpoint = try Endpoint.bounded(unusual).url(on: saved.baseURL)
        XCTAssertTrue(endpoint.absoluteString.hasSuffix("/id%2Fa%3F%23/bounded"))
        XCTAssertNil(endpoint.query)
        XCTAssertNil(endpoint.fragment)
    }

    #if canImport(CryptoKit)
    func testDeviceSignatureBindsRequestAndToken() throws {
        let signer = DeviceProof()
        let key = signer.makeKey()
        let url = try XCTUnwrap(URL(string: "https://desktop.example/sub/api/auth/session?omit=1#omit"))
        let subject = UUID().uuidString
        let jwt = try signer.sign(method: "GET", url: url, key: key, accessToken: subject)
        let parts = jwt.split(separator: ".").map(String.init)
        guard parts.count == 3 else { return XCTFail("无效签名格式") }
        func decode(_ text: String) throws -> Data {
            let standard = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            return try XCTUnwrap(Data(base64Encoded: standard + String(repeating: "=", count: (4 - standard.count % 4) % 4)))
        }
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: decode(parts[1])) as? [String: Any])
        XCTAssertEqual(payload["htu"] as? String, "https://desktop.example/sub/api/auth/session")
        XCTAssertEqual(payload["htm"] as? String, "GET")
        let encodedHash = try XCTUnwrap(payload["ath"] as? String)
        XCTAssertEqual(try decode(encodedHash), Data(SHA256.hash(data: Data(subject.utf8))))
        let publicKey = try P256.Signing.PrivateKey(rawRepresentation: key).publicKey
        let signature = try P256.Signing.ECDSASignature(rawRepresentation: decode(parts[2]))
        XCTAssertTrue(publicKey.isValidSignature(signature, for: Data(parts.prefix(2).joined(separator: ".").utf8)))
    }
    #endif
}

struct TestProofs: ProofProvider {
    func makeKey() -> Data { Data(UUID().uuidString.utf8) }
    func sign(method: String, url: URL, key: Data, accessToken: String?) throws -> String {
        // 兑换时不绑定旧令牌，签发 WS 票据的 POST 则和受保护的 GET 一样须绑定会话。
        let exchange = method == "POST" && url.path.hasSuffix("/oauth/token")
        guard !key.isEmpty, exchange == (accessToken == nil) else { throw T3Error.proofRejected }
        return UUID().uuidString
    }
}

final class TestVault: CredentialVault, @unchecked Sendable {
    private let lock = NSLock()
    private var records: [UUID: Data] = [:]
    private var fail = false

    func rejectWrites() {
        lock.lock()
        defer { lock.unlock() }
        fail = true
    }

    func read(for id: UUID) throws -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return records[id]
    }

    func remove(for id: UUID) throws {
        lock.lock()
        defer { lock.unlock() }
        records[id] = nil
    }

    func save(_ data: Data, for id: UUID) throws {
        lock.lock()
        defer { lock.unlock() }
        if fail { throw T3Error.keychain }
        records[id] = data
    }
}

actor TestHost: HTTPTransport {
    enum Mode {
        case standard, device, redirect, otherPort, blocked, missingVersion, newHost, proofError
        case anonymous, denied, legacy, differentSession, lost, expiredLink, wrongThread
    }
    struct Counts {
        var exchanges = 0
        var renewals = 0
        var authorized = 0
        var shells = 0
        var formEscaped = false
    }
    private var mode = Mode.standard
    private(set) var counts = Counts()
    func set(_ next: Mode) { mode = next }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = try XCTUnwrap(request.url)
        XCTAssertEqual(url.host, "desktop.example")
        XCTAssertTrue(url.path.hasPrefix("/office/"))
        XCTAssertNil(url.query)
        XCTAssertNil(url.fragment)
        XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
        let auth = request.value(forHTTPHeaderField: "Authorization")
        let signed = request.value(forHTTPHeaderField: "DPoP") != nil
        if auth != nil {
            counts.authorized += 1
            XCTAssertEqual(signed, auth?.hasPrefix("DPoP ") == true)
        }
        func reply(_ object: [String: Any], _ status: Int = 200, at target: URL? = nil) throws -> (Data, HTTPURLResponse) {
            let response = try XCTUnwrap(HTTPURLResponse(url: target ?? url, statusCode: status,
                                                        httpVersion: nil, headerFields: nil))
            return (try JSONSerialization.data(withJSONObject: object), response)
        }
        if url.path.hasSuffix("/.well-known/t3/environment") {
            XCTAssertNil(auth)
            XCTAssertFalse(signed)
            if mode == .blocked { throw T3Error.localNetworkDenied }
            if mode == .redirect { return try reply([:], 307) }
            if mode == .otherPort { return try reply([:], at: URL(string: "https://desktop.example:8443/office/")) }
            var descriptor: [String: Any] = ["label": "Desktop", "environmentId": mode == .newHost ? "b" : "a",
                                             "serverVersion": "test", "capabilities": ["accessTokenRenewal": mode == .device]]
            if mode != .missingVersion { descriptor["orchestrationProtocolVersion"] = 2 }
            return try reply(descriptor)
        }
        if url.path.hasSuffix("/oauth/token") {
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertNil(auth)
            let body = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
            XCTAssertTrue(body.contains("client_device_type=mobile"))
            XCTAssertTrue(body.contains("grant_type=urn%3Aietf%3Aparams%3Aoauth%3Agrant-type%3Atoken-exchange"))
            if body.contains("%3Aenvironment-bootstrap") {
                counts.exchanges += 1
                counts.formEscaped = body.contains("left%2Bmiddle%26%3Dright")
                XCTAssertTrue(body.contains("scope=orchestration%3Aread"))
                if mode == .lost { throw URLError(.networkConnectionLost) }
                if mode == .expiredLink { return try reply(["reason": "invalid_credential"], 401) }
            } else {
                counts.renewals += 1
                XCTAssertTrue(signed)
                let accessType = TokenResponse.accessType.replacingOccurrences(of: ":", with: "%3A")
                XCTAssertTrue(body.contains("subject_token_type=" + accessType))
                XCTAssertFalse(body.contains("scope="))
                await Task.yield()
            }
            return try reply(["token_type": signed ? "DPoP" : "Bearer", "access_token": UUID().uuidString,
                              "issued_token_type": TokenResponse.accessType, "expires_in": 60,
                              "scope": "orchestration:read orchestration:operate"])
        }
        if url.path.hasSuffix("/api/auth/session") {
            let descriptor = ["sessionMethods": ["bearer-access-token", "dpop-access-token"]]
            if auth == nil || mode == .anonymous { return try reply(["authenticated": false, "auth": descriptor]) }
            if mode == .proofError { return try reply(["dpopFailureReason": "invalid_signature"], 401) }
            let full = ["orchestration:read", "orchestration:operate"]
            var state: [String: Any] = ["authenticated": true, "auth": descriptor, "scopes": full,
                                        "sessionMethod": signed ? "dpop-access-token" : "bearer-access-token",
                                        "sessionId": mode == .differentSession ? "another" : "same"]
            if mode != .legacy { state["permissions"] = mode == .denied ? [] : (signed ? full : ["orchestration:read"]) }
            return try reply(state)
        }
        XCTAssertNotNil(auth)
        if url.path.hasSuffix("/api/auth/websocket-ticket/rpc") {
            XCTAssertEqual(request.httpMethod, "POST")
            return try reply(["ticket": UUID().uuidString, "expiresAt": "1970-01-01T00:02:00Z"])
        }
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-t3-orchestration-protocol"), "2")
        if url.path.hasSuffix("/api/orchestration/shell") {
            counts.shells += 1
            return try reply([
                "snapshotSequence": 88,
                "projects": [["id": "p1", "title": "same", "workspaceRoot": "/one"],
                             ["id": "p2", "title": "same", "workspaceRoot": "/two"],
                             ["id": "p3", "title": "empty", "workspaceRoot": "/three"]],
                "threads": [["id": "t1", "title": "same", "projectId": "p1", "status": "idle", "updatedAt": "2026-01-01T00:00:00Z"]],
                "archivedThreads": [["id": "t2", "title": "same", "projectId": "p2", "status": "idle", "updatedAt": "2026-01-01T00:00:00Z"]]
            ])
        }
        XCTAssertTrue(url.path.hasSuffix("/api/orchestration/threads/t2/bounded"))
        let id = mode == .wrongThread ? "t1" : "t2"
        let rows: [[String: Any]] = [
            ["sourceThreadId": id, "visibility": "local", "sourceItemId": "i1", "position": 0,
             "item": ["id": "i1", "threadId": id, "type": "command_execution", "description": "Read files"]],
            ["sourceThreadId": id, "visibility": "local", "sourceItemId": "i2", "position": 1,
             "item": ["id": "i2", "threadId": id, "type": "assistant_message", "messageId": "m1", "text": "**done**"]],
            ["sourceThreadId": id, "visibility": "local", "sourceItemId": "i3", "position": 2,
             "item": ["id": "i3", "threadId": id, "type": "notification", "summary": "Updated"]]
        ]
        let projection: [String: Any] = ["thread": ["id": id, "projectId": "p2", "title": "same"],
                                         "messages": [], "visibleTurnItems": rows]
        return try reply(["snapshotSequence": 5, "historyCursor": NSNull(), "latestLocalTurnOrdinal": 2,
                          "hasMoreHistory": false, "projection": projection])
    }
}
