import Foundation
import XCTest
@testable import T3ClientCore

final class CodeReviewTests: XCTestCase {
    private func client(_ peer: ReviewPeer) async throws -> ReviewSession {
        let shell = try await peer.snapshot()
        let profile = ConnectionProfile(id: UUID(), baseURL: try XCTUnwrap(URL(string: "https://test.example")),
                                        environmentId: "isolated", label: "测试", serverVersion: "test", requestedAccess: .sourceControl)
        let target = ReviewTarget(profile: profile, windowID: UUID(), project: shell.projects[0], thread: shell.threads[0])
        return ReviewSession(target: target, epoch: UUID(), transport: peer)
    }

    func testPermissionsAndTypedReplies() throws {
        let read = SessionAccess(canOperate: false, kind: .bearer)
        XCTAssertNoThrow(try ThreadPatch.permission.check(read))
        XCTAssertNoThrow(try RefreshGit.permission.check(read))
        XCTAssertThrowsError(try ListReviewFiles.permission.check(read))
        XCTAssertThrowsError(try CheckoutBranch.permission.check(SessionAccess(canOperate: true, kind: .bearer)))
        XCTAssertFalse(PairingAccess.interactive.scopes(separateFileAccess: true).contains("source-control:write"))
        XCTAssertTrue(PairingAccess.sourceControl.scopes(separateFileAccess: true).contains("source-control:write"))
        var routes = RPCSubscriptions()
        let id = try XCTUnwrap(CommandID("files"))
        _ = try routes.start(.command(id), ListReviewFiles(cwd: "/repo", directoryPath: nil))
        let success = Data(#"{"_tag":"Exit","requestId":"1","exit":{"_tag":"Success","value":{"entries":[],"truncated":true}}}"#.utf8)
        guard case .reply(_, .auxiliary(let answer)) = try routes.decode(success) else { return XCTFail() }
        XCTAssertEqual((answer as? ReviewDirectory)?.truncated, true)
        routes.retire(id)
        guard case .retired = try routes.decode(success) else { return XCTFail() }
        let write = try XCTUnwrap(CommandID("branch"))
        _ = try routes.start(.command(write), CheckoutBranch(cwd: "/repo", refName: "next"))
        let failure = Data(#"""
        {"_tag":"Exit","requestId":"2","exit":{"_tag":"Failure","cause":[{"error":{"_tag":"EnvironmentAuthorizationError",
        "requiredScope":"orchestration:operate","requiredPermission":"source-control:write"}}]}}
        """#.utf8)
        guard case .receipt(_, .failure(.gitDenied)) = try routes.decode(failure) else { return XCTFail() }
    }

    func testRunBoundDiffAndQuotedPaths() async throws {
        let peer = ReviewPeer()
        let session = try await client(peer)
        let turns = try await session.turns()
        XCTAssertEqual(turns.map(\.number), [3])
        XCTAssertEqual(turns.first?.id.rawValue, "settled")
        let turn = try XCTUnwrap(turns.first)
        let single = try await session.diff(turn, full: false)
        XCTAssertEqual(single.files.map(\.path), ["中文 路径.txt"])
        XCTAssertEqual(single.insertions, 2)
        XCTAssertEqual(single.deletions, 1)
        let full = try await session.diff(turn, full: true)
        XCTAssertTrue(full.truncated)
        XCTAssertEqual(full.files.count, 2)
        XCTAssertEqual(full.files.last?.repository, "子仓库")
        XCTAssertEqual(full.files.last?.path, "旧.txt")
        XCTAssertTrue(full.files.last?.removed == true)
        let wrong = CheckpointPatch(threadId: try XCTUnwrap(ThreadID("other")), fromTurnCount: 2,
                                    toTurnCount: 3, diff: "", repositories: nil)
        XCTAssertThrowsError(try ReviewPatch(checkpoint: wrong, target: session.target, turn: turn, full: false))
        let long = CheckpointPatch(threadId: session.target.scope.threadId, fromTurnCount: 0, toTurnCount: 3,
                                   diff: "diff --git a/x b/x\n@@ -0,0 +1,900 @@\n" + String(repeating: "+x\n", count: 900), repositories: nil)
        let preview = try ReviewPatch(checkpoint: long, target: session.target, turn: turn, full: true)
        XCTAssertTrue(preview.truncated)
        XCTAssertEqual(preview.insertions, 900)
    }

    func testFileBoundariesAndTruncation() async throws {
        let session = try await client(ReviewPeer())
        let directory = try await session.directory("文档", in: session.primary)
        XCTAssertEqual(directory.entries.first?.name, "图 1.md")
        let file = try await session.file("文档/图 1.md", in: session.primary)
        XCTAssertTrue(file.truncated)
        XCTAssertEqual(file.byteLength, 6_000_000)
        for invalid in ["../secret", "文档/../secret", "/absolute", "C:/other", "a\\..\\b", "./file", "a//b"] {
            XCTAssertFalse(ReviewLocation.relative(invalid))
        }
        do {
            _ = try await session.file("文档/另一个文件", in: session.primary)
            XCTFail("不能展示上一请求的文件")
        } catch { XCTAssertEqual(error as? T3Error, .reviewChanged) }
        XCTAssertTrue(ReviewLocation.same("C:\\repo\\中文", "c:/repo/中文"))
        XCTAssertFalse(ReviewLocation.same("/repo", "/REPO"))
    }

    func testRejectDirtyRevokedAndDesktopChanges() async throws {
        let peer = ReviewPeer()
        let session = try await client(peer)
        let repo = try await session.repository(session.primary)
        let ref = try XCTUnwrap(repo.refs.first { $0.name == "next" })
        let plan = try await session.prepare(.checkout(ref), in: repo)
        for condition in [ReviewPeer.Condition.dirty, .changed, .denied, .busy, .moved] {
            await peer.set(condition)
            do {
                _ = try await session.execute(plan)
                XCTFail("过期计划写入了电脑")
            } catch {
                let expected: T3Error = condition == .denied ? .gitDenied : (condition == .busy ? .threadBusy : .reviewChanged)
                XCTAssertEqual(error as? T3Error, expected)
            }
        }
        await peer.set(.dirty)
        let dirty = try await session.repository(session.primary)
        do {
            _ = try await session.prepare(.checkout(ref), in: dirty)
            XCTFail()
        } catch { XCTAssertEqual(error as? T3Error, .dirtyCheckout) }
        let writes = await peer.writes
        XCTAssertEqual(writes, [])
    }

    func testCheckoutVerifiesMetadataAndExpectedNull() async throws {
        let peer = ReviewPeer()
        let session = try await client(peer)
        let repo = try await session.repository(session.primary)
        let ref = try XCTUnwrap(repo.refs.first { $0.name == "next" })
        let plan = try await session.prepare(.checkout(ref), in: repo)
        guard case .switched("next", "/repo") = try await session.execute(plan) else { return XCTFail() }
        let writes = await peer.writes
        XCTAssertEqual(writes, ["vcs.switchRef", "orchestration.dispatchCommand"])
        let body = try await peer.bindingBody()
        XCTAssertTrue(body["expectedWorktreePath"] is NSNull)
        XCTAssertTrue(body["worktreePath"] is NSNull)
        XCTAssertEqual(body["expectedBranch"] as? String, "main")
        XCTAssertEqual(body["branch"] as? String, "next")
    }

    func testCheckoutStopsBeforeBindingIfDesktopAdvancesSameBranch() async throws {
        let peer = ReviewPeer()
        let session = try await client(peer)
        let repo = try await session.repository(session.primary)
        let ref = try XCTUnwrap(repo.refs.first { $0.name == "next" })
        let plan = try await session.prepare(.checkout(ref), in: repo)
        await peer.set(.advanceAfterCheckout)
        do { _ = try await session.execute(plan); XCTFail("不能绑定已经变化的 HEAD") }
        catch { XCTAssertEqual(error as? T3Error, .reviewChanged) }
        let writes = await peer.writes
        XCTAssertEqual(writes, ["vcs.switchRef"])
        let shell = try await peer.snapshot()
        XCTAssertEqual(shell.threads.first?.branch, "main")
    }

    func testCreationRejectionAndLostReceiptNeverReplay() async throws {
        let peer = ReviewPeer()
        let session = try await client(peer)
        let repo = try await session.repository(session.primary)
        let base = try XCTUnwrap(repo.current)
        let plan = try await session.prepare(.create(base: base, name: "topic/m7"), in: repo)
        await peer.set(.refused)
        do { _ = try await session.execute(plan); XCTFail() }
        catch { XCTAssertEqual(error as? T3Error, .commandRejected) }
        await peer.set(.lost)
        do { _ = try await session.execute(plan); XCTFail() }
        catch { XCTAssertEqual(error as? T3Error, .worktreeUnconfirmed) }
        do { _ = try await session.execute(plan); XCTFail() }
        catch { XCTAssertEqual(error as? T3Error, .reviewChanged) }
        let refreshed = try await session.repository(session.primary)
        XCTAssertTrue(refreshed.checkouts.contains { $0.worktreePath == "/managed/m7" })
        let writes = await peer.writes
        XCTAssertEqual(writes, ["vcs.createWorktree", "vcs.createWorktree"])
        let snapshot = try await peer.snapshot()
        XCTAssertNil(snapshot.threads[0].worktreePath)
    }

    func testCreateThenConfirmExactWorktreeAndRejectInvalidRefs() async throws {
        for invalid in ["-f", "bad..ref", "main.lock", "HEAD", "a/@{x", "a//b", "a ", "a/.b", "a:b"] {
            XCTAssertFalse(GitRef.valid(invalid), invalid)
        }
        let peer = ReviewPeer()
        let session = try await client(peer)
        let repo = try await session.repository(session.primary)
        let plan = try await session.prepare(.create(base: XCTUnwrap(repo.current), name: "topic/m7"), in: repo)
        guard case .created("topic/m7", "/managed/m7") = try await session.execute(plan) else { return XCTFail() }
        let refreshed = try await session.repository(session.primary)
        let ref = try XCTUnwrap(refreshed.checkouts.first { $0.name == "topic/m7" })
        let binding = try await session.prepare(.bind(ref), in: refreshed)
        guard case .switched("topic/m7", "/managed/m7") = try await session.execute(binding) else { return XCTFail() }
        let snapshot = try await peer.snapshot()
        XCTAssertEqual(snapshot.threads[0].worktreePath, "/managed/m7")
        let writes = await peer.writes
        XCTAssertEqual(writes, ["vcs.createWorktree", "orchestration.dispatchCommand"])
    }
}

private actor ReviewPeer: ReviewTransport {
    enum Condition { case ready, dirty, changed, denied, busy, moved, refused, lost, advanceAfterCheckout }
    private var condition = Condition.ready
    private var branch = "main"
    private var threadBranch = "main"
    private var tree: String?
    private var created = false
    private var binding = Data()
    private(set) var writes: [String] = []

    func set(_ condition: Condition) { self.condition = condition }

    func snapshot() throws -> ShellSnapshot {
        var thread = ["id": "t", "projectId": "p", "title": "测试", "status": "idle", "updatedAt": "test",
                      "branch": condition == .moved ? "desktop" : threadBranch]
        thread["worktreePath"] = tree
        let shell: [String: Any] = ["snapshotSequence": 4, "threads": [thread], "archivedThreads": [],
                                    "projects": [["id": "p", "title": "测试", "workspaceRoot": "/repo"]]]
        return try JSONDecoder().decode(ShellSnapshot.self, from: JSONSerialization.data(withJSONObject: shell))
    }

    func bindingBody() throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: binding) as? [String: Any])
    }

    func reviewShell(target: ReviewTarget, epoch: UUID, writing: Bool) throws -> ShellSnapshot {
        if condition == .denied { throw T3Error.gitDenied }
        if writing, branch == "next", condition == .advanceAfterCheckout { condition = .changed }
        return try snapshot()
    }

    func reviewRPC<R: ReviewRequest>(_ request: R, target: ReviewTarget, epoch: UUID) throws -> R.Answer {
        let value: [String: Any]
        let patch = #"""
        diff --git a/x b/x
        --- a/x
        +++ "b/\344\270\255\346\226\207 路径.txt"
        @@ -1 +1,2 @@
        -old
        +new
        +++content
        """#
        switch request {
        case is ReviewProjection:
            let runs: [[String: Any]] = [["id": "settled", "threadId": "t", "status": "completed", "ordinal": 9],
                                         ["id": "other", "threadId": "t", "status": condition == .busy ? "running" : "completed", "ordinal": 10]]
            value = ["thread": ["id": "t", "projectId": "p", "branch": threadBranch, "title": "测试"], "runs": runs,
                     "checkpoints": [["threadId": "t", "runId": "settled", "appRunOrdinal": 3, "status": "ready"],
                                     ["threadId": "t", "runId": NSNull(), "appRunOrdinal": NSNull(), "status": "ready"]]]
        case let turn as TurnPatch:
            value = ["threadId": "t", "fromTurnCount": turn.fromTurnCount, "toTurnCount": turn.toTurnCount, "diff": patch]
        case is ThreadPatch:
            value = ["threadId": "t", "fromTurnCount": 0, "toTurnCount": 3, "diff": patch,
                     "repositories": [["name": "子仓库", "repositoryPath": "/repo/sub",
                                       "diff": "diff --git a/旧.txt b/旧.txt\n--- a/旧.txt\n+++ /dev/null\n@@ -1 +0,0 @@\n-x\n\n[truncated]"]]]
        case is ListReviewFiles: value = ["entries": [["path": "文档/图 1.md", "kind": "file"]], "truncated": false]
        case is ReadReviewFile:
            value = ["relativePath": "文档/图 1.md", "contents": "开头", "truncated": true, "byteLength": 6_000_000]
        case is ReviewFolders: value = ["folders": []]
        case is WorktreeThreads: value = ["threadIds": []]
        case let status as RefreshGit:
            let changes: [String: Any] = ["files": [], "rootPath": status.cwd, "insertions": 0, "deletions": 0]
            value = ["isRepo": true, "hasWorkingTreeChanges": condition == .dirty, "workingTree": changes,
                     "refName": status.cwd == "/repo" ? branch : "topic/m7", "headSha": condition == .changed ? "moved" : "base",
                     "refsDigest": created ? "created" : "before", "hasUpstream": false, "aheadCount": 0, "behindCount": 0]
        case is ListGitRefs:
            var rows: [[String: Any]] = [
                ["name": branch, "current": true, "isDefault": branch == "main", "worktreePath": "/repo"],
                ["name": branch == "main" ? "next" : "main", "current": false, "isDefault": branch != "main"]
            ]
            if created { rows.append(["name": "topic/m7", "current": false, "isDefault": false, "worktreePath": "/managed/m7"]) }
            value = ["isRepo": true, "isAtRepositoryRoot": true, "refs": rows, "totalCount": rows.count]
        case let request as CheckoutBranch:
            writes.append(R.method)
            branch = request.refName
            value = ["refName": branch]
        case let request as CreateWorktree:
            writes.append(R.method)
            let data = try JSONEncoder().encode(request)
            let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertTrue(payload["path"] is NSNull)
            XCTAssertEqual(request.refName, "main")
            if condition == .refused { throw T3Error.commandRejected }
            created = true
            if condition == .lost { throw T3Error.network }
            value = ["worktree": ["refName": request.newRefName, "path": "/managed/m7"]]
        case let request as BindWorkspace:
            writes.append(R.method)
            binding = try JSONEncoder().encode(request)
            tree = request.worktreePath
            threadBranch = request.branch
            value = ["sequence": 4]
        default: throw T3Error.invalidResponse
        }
        return try JSONDecoder().decode(R.Answer.self, from: JSONSerialization.data(withJSONObject: value))
    }
}
