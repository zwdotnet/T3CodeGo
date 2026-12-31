import Foundation
import XCTest
@testable import T3ClientCore

final class MediaAccessTests: XCTestCase {
    func testFileReadGrantAndOldPairings() throws {
        let read = "orchestration:read"
        let operate = "orchestration:operate"
        let files = "filesystem:read"
        XCTAssertEqual(PairingAccess.interactive.scopes(separateFileAccess: true), [read, operate, files])
        XCTAssertEqual(PairingAccess.readOnly.scopes(separateFileAccess: true), [read, files])
        XCTAssertEqual(PairingAccess.readOnly.scopes(separateFileAccess: false), [read])
        let profile = ConnectionProfile(id: UUID(), baseURL: try XCTUnwrap(URL(string: "https://test.example")),
                                        environmentId: "studio", label: "Test", serverVersion: "test", requestedAccess: .interactive)
        let response = TokenResponse(accessToken: UUID().uuidString, kind: .bearer, issuedType: TokenResponse.accessType,
                                     expiresIn: 120, scope: read)
        let grant = try SessionGrant(profile: profile, response: response, key: nil, now: Date())
        func access(_ permissions: [String]?, legacy: Bool = false) throws -> SessionAccess {
            var auth: [String: Any] = ["sessionMethods": [TokenKind.bearer.method]]
            if !legacy { auth["serverUpdateScope"] = "environment:maintain" }
            var fields: [String: Any] = ["auth": auth, "authenticated": true,
                                         "sessionMethod": TokenKind.bearer.method, "scopes": [read, operate]]
            fields["permissions"] = permissions
            let session = try JSONDecoder().decode(SessionState.self, from: JSONSerialization.data(withJSONObject: fields))
            return try session.access(for: grant)
        }
        let previous = try access([read, operate])
        XCTAssertTrue(previous.canOperate)
        XCTAssertFalse(previous.canReadFiles)
        let current = try access([read, files])
        XCTAssertTrue(current.canReadFiles)
        XCTAssertFalse(current.canOperate)
        XCTAssertFalse(try access(nil).canReadFiles)
        XCTAssertTrue(try access(nil, legacy: true).canReadFiles)
        XCTAssertThrowsError(try access([]))
    }

    func testFileTicketPathsAndPermissionFailure() throws {
        let thread = try XCTUnwrap(ThreadID("main"))
        let source = try ChatImageSource("file:///D:/demo%20files/画册%20(2).pptx#page=1")
        guard case .file(let path) = source else { return XCTFail("缺少文件路径") }
        XCTAssertEqual(path, "D:/demo files/画册 (2).pptx")
        let document = try ReadThreadFile(threadId: thread, path: path, download: true)
        XCTAssertEqual(document.resource.disposition, "attachment")
        XCTAssertNil(document.resource.hostOnly)
        let inline = try ReadThreadFile(threadId: thread, path: "导出/示例 (3).png", download: false)
        XCTAssertEqual(inline.resource._tag, "media-file")
        XCTAssertEqual(inline.resource.hostOnly, true)
        XCTAssertNil(inline.resource.disposition)
        XCTAssertThrowsError(try ReadThreadFile(threadId: thread, path: "//external/1.png", download: false))
        XCTAssertEqual(try ChatImageSource("图%23片.png"), .file("图#片.png"))
        XCTAssertTrue(ChatFileSource.isWebFile(try XCTUnwrap(URL(string: "https://example.test/report.PPTX"))))
        XCTAssertFalse(ChatFileSource.isWebFile(try XCTUnwrap(URL(string: "https://example.test/docs"))))
        var routes = RPCSubscriptions()
        let id = try XCTUnwrap(CommandID("file"))
        _ = try routes.start(.command(id), document)
        let denied = Data(#"""
        {"_tag":"Exit","requestId":"1","exit":{"_tag":"Failure","cause":[{"error":{
          "_tag":"EnvironmentAuthorizationError","requiredScope":"orchestration:read","requiredPermission":"filesystem:read"}}]}}
        """#.utf8)
        guard case .receipt(_, .failure(.fileReadDenied)) = try routes.decode(denied) else {
            return XCTFail("文件读取拒绝应单独处理")
        }
        let missing = Data(#"""
        {"_tag":"Exit","requestId":"1","exit":{"_tag":"Failure","cause":[{"error":{"_tag":"AssetWorkspaceAssetNotFoundError"}}]}}
        """#.utf8)
        guard case .receipt(_, .failure(.fileUnavailable)) = try routes.decode(missing) else { return XCTFail() }
    }

    func testRunningFirstThenMostRecentIncludingLiveChanges() throws {
        let json = #"""
        {"snapshotSequence":4,"projects":[{"id":"p","title":"Test","workspaceRoot":"/project"}],"threads":[
          {"id":"old","projectId":"p","title":"A","status":"idle","updatedAt":"2026-03-01T00:00:00Z"},
          {"id":"new","projectId":"p","title":"B","status":"completed","updatedAt":"2026-03-01T00:00:00.250Z"},
          {"id":"busy","projectId":"p","title":"C","status":"running","updatedAt":"2026-02-27T00:00:00Z"},
          {"id":"child","projectId":"p","title":"D","status":"running","lineage":{"relationshipToParent":"subagent"},"updatedAt":"2026-04-01T00:00:00Z"},
          {"id":"live","projectId":"p","title":"E","status":"idle","activityRunStatus":"starting","updatedAt":"2026-02-28T00:00:00Z"},
          {"id":"wait","projectId":"p","title":"F","status":"waiting","activeRunId":"w","updatedAt":"2026-03-01T07:30:00+08:00"}
        ],"archivedThreads":[]}
        """#
        var shell = try JSONDecoder().decode(ShellSnapshot.self, from: Data(json.utf8))
        XCTAssertEqual(shell.listedThreads(archived: false).map(\.id.rawValue), ["live", "busy", "new", "old", "wait"])
        XCTAssertEqual(shell.threads.first?.id.rawValue, "old")
        let update = #"""
        {"kind":"thread.updated","sequence":5,"location":"active","thread":{
          "id":"live","projectId":"p","title":"E","status":"completed","updatedAt":"2026-04-01T00:00:00Z"}}
        """#
        try shell.apply(JSONDecoder().decode(ShellChange.self, from: Data(update.utf8)))
        XCTAssertEqual(shell.listedThreads(archived: false).map(\.id.rawValue), ["busy", "live", "new", "old", "wait"])
    }
}
