import Foundation
import XCTest
@testable import T3ClientCore

final class M6Tests: XCTestCase {
    private typealias Object = [String: Any]

    private func decode<T: Decodable>(_ object: Object) throws -> T {
        try JSONDecoder().decode(T.self, from: JSONSerialization.data(withJSONObject: object))
    }

    private func object<T: Encodable>(_ value: T) throws -> Object {
        try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? Object)
    }

    func testSidebarFiltersDelegationWithoutChangingReplayOrForks() throws {
        func row(_ id: String, _ metadata: Object = [:]) -> Object {
            var value: Object = ["id": id, "projectId": "p", "title": "同名", "status": "idle", "updatedAt": "test"]
            value.merge(metadata) { _, new in new }
            return value
        }
        let child = row("child", ["lineage": ["relationshipToParent": "subagent", "parentThreadId": "main"]])
        let remote = row("remote", ["delegatedFrom": ["threadId": "main", "environmentId": "other"]])
        let fork = row("fork", ["lineage": ["relationshipToParent": "fork", "parentThreadId": "main"]])
        let old = row("old", ["lineage": ["parentThreadId": "main"]])
        var shell: ShellSnapshot = try decode(["snapshotSequence": 7,
            "projects": [["id": "p", "title": "同名", "workspaceRoot": "/p"]],
            "threads": [row("main"), child, fork, old], "archivedThreads": [remote, row("archived")]])
        XCTAssertEqual(shell.listedThreads(archived: false).map(\.id.rawValue), ["main", "fork", "old"])
        XCTAssertEqual(shell.listedThreads(archived: true).map(\.id.rawValue), ["archived"])
        XCTAssertEqual(shell.thread(ThreadID("child")!)?.parentID(in: "env")?.rawValue, "main")
        XCTAssertNil(shell.thread(ThreadID("remote")!)?.parentID(in: "env"))
        let update: ShellChange = try decode(["sequence": 8, "kind": "thread.updated", "location": "active",
                                              "thread": row("old", ["delegatedFrom": ["threadId": "main", "environmentId": "env"]])])
        try shell.apply(update)
        let restored = try JSONDecoder().decode(ShellSnapshot.self, from: JSONEncoder().encode(shell))
        XCTAssertEqual(restored.snapshotSequence, 8)
        XCTAssertEqual(restored.threads.count, 4)
        XCTAssertEqual(restored.listedThreads(archived: false).map(\.id.rawValue), ["main", "fork"])
    }

    func testCatalogRoutesReasoningPreservingOtherOptionsAndSingleThreadModes() throws {
        let model: ThreadListing.Model = try decode(["provider": "local", "model": "fixture",
                                                     "options": ["fast": true, "effort": "low"] as Object])
        var routes = RPCSubscriptions()
        let id = CommandID("config")!
        _ = try routes.start(.command(id), ReadModelCatalog())
        let data = Data(#"""
        {"_tag":"Exit","requestId":"1","exit":{"_tag":"Success","value":{"providers":[
          {"instanceId":"local","enabled":true,"installed":true,"models":[
             {"slug":"fixture","name":"示例","capabilities":{"optionProfileId":"a"}}],
           "workspaceSnapshots":[{"cwd":"/p","slashCommands":[{"name":"review"}]}]},
          {"instanceId":"other","enabled":false,"installed":true,"models":[]}],
          "modelCapabilityProfiles":{"a":[{"id":"effort","type":"select","role":"reasoning","label":"推理",
            "options":[{"id":"low","label":"低"},{"id":"high","label":"高"}]}]}}}}
        """#.utf8)
        guard case .reply(let request, .catalog(let catalog)) = try routes.decode(data) else { return XCTFail() }
        XCTAssertEqual(request, id)
        XCTAssertEqual(catalog.providers.count, 1)
        XCTAssertEqual(catalog.provider(for: model)?.commands(in: "/p").first?.token, "/review")
        XCTAssertTrue(catalog.provider(for: model)?.commands(in: "/other").isEmpty == true)
        let descriptor = try XCTUnwrap(catalog.reasoning(for: model, in: "/p").first)
        let high = model.setting(descriptor, to: "high")
        XCTAssertEqual(high.value(for: "effort"), "high")
        XCTAssertEqual(high.options?.first(where: { $0.id == "fast" })?.value, .flag(true))
        XCTAssertEqual(model.setting(descriptor, to: "invalid"), model)
        let target = ThreadID("target")!
        let changes: [(ThreadSetting, String, String)] = [(.model(high), "thread.model-selection.set", "modelSelection"),
            (.runtime(.approvalRequired), "thread.runtime-mode.set", "runtimeMode"),
            (.interaction(.plan), "thread.interaction-mode.set", "interactionMode")]
        for (change, type, key) in changes {
            let frame = try object(SetThreadOption(change, threadId: target))
            XCTAssertEqual(frame["type"] as? String, type)
            XCTAssertEqual(frame["threadId"] as? String, "target")
            XCTAssertEqual(Set(frame.keys), ["commandId", "type", "threadId", key])
        }
        routes.retire(id)
        guard case .retired = try routes.decode(data) else { return XCTFail() }
    }

    func testLaunchBindsInitialMessageAndDoesNotRequireASequenceInReply() throws {
        let file = MessageDispatch.Attachment(type: .file, id: "pending-test", name: "note.txt", mimeType: "text/plain", sizeBytes: 12)
        let command = try ThreadLaunch(projectId: ProjectID("p")!, threadId: ThreadID("new")!,
                                       model: .init(instanceId: "local", model: "fixture"), runtimeMode: .approvalRequired,
                                       interactionMode: .plan, text: "", attachments: [file])
        let copy = try JSONDecoder().decode(ThreadLaunch.self, from: JSONEncoder().encode(command))
        XCTAssertEqual(copy, command)
        XCTAssertEqual(copy.initialMessage.attachments, [file])
        var routes = RPCSubscriptions()
        let frame = try routes.start(.command(copy.commandId), copy)
        let request = try XCTUnwrap(JSONSerialization.jsonObject(with: frame) as? Object)
        XCTAssertEqual(request["tag"] as? String, "orchestration.launchThread")
        let payload = try XCTUnwrap(request["payload"] as? Object)
        XCTAssertEqual((payload["workspaceStrategy"] as? Object)?["type"] as? String, "root")
        XCTAssertEqual((payload["initialMessage"] as? Object)?["messageId"] as? String, command.initialMessage.messageId.rawValue)
        let response = Data(#"""
        {"_tag":"Exit","requestId":1,"exit":{"_tag":"Success","value":{"threadId":"new","resumed":false,
         "projection":{"thread":{"id":"new","projectId":"p","title":"示例"}}}}}
        """#.utf8)
        guard case .reply(let id, .launched(let value)) = try routes.decode(response) else { return XCTFail() }
        XCTAssertEqual(id, command.commandId)
        XCTAssertEqual(value.projection.thread.projectId, command.projectId)
        XCTAssertEqual(value.threadId, command.threadId)
        let failure = Data(#"{"_tag":"Exit","requestId":1,"exit":{"_tag":"Failure","cause":[]}}"#.utf8)
        guard case .receipt(let uncertain, .failure(.launchUnconfirmed)) = try routes.decode(failure) else {
            return XCTFail("提交后的投影读取错误必须保留原命令")
        }
        XCTAssertEqual(uncertain, command.commandId)
    }

    func testAttachmentLimitsExpiryAndSameOriginPath() throws {
        let base = try XCTUnwrap(URL(string: "https://desktop.example:9443/prefix"))
        let now = Date(timeIntervalSince1970: 1)
        let good = "/api/attachments/upload/fixture.sig"
        func ticket(_ path: String) throws -> AttachmentTicket { try decode(["relativeUrl": path, "expiresAt": 2000]) }
        XCTAssertEqual(try ticket(good).url(on: base, uploading: true, now: now).absoluteString, base.absoluteString + good)
        XCTAssertThrowsError(try ticket(good).url(on: base, uploading: true, now: now.addingTimeInterval(1)))
        for path in ["https://outside.example" + good, "//outside.example", good + "/../x", good + "?x", good + "%2f"] {
            XCTAssertThrowsError(try ticket(path).url(on: base, uploading: true, now: now))
        }
        XCTAssertThrowsError(try ticket("/api/assets/a/%2e%2e").url(on: base, uploading: false, now: now))
        let limits = UploadLimits(images: true, files: 12, questions: false)
        let file = AttachmentUpload(type: .file, name: "note.txt", mimeType: "text/plain", sizeBytes: 12)
        XCTAssertNoThrow(try limits.validate(file))
        XCTAssertThrowsError(try UploadLimits(images: true).validate(file))
        XCTAssertThrowsError(try limits.validate(.init(type: .file, name: "note.txt", mimeType: "text/plain", sizeBytes: 13)))
        XCTAssertThrowsError(try limits.validate(.init(type: .image, name: "a.svg", mimeType: "image/svg+xml", sizeBytes: 4)))
        let large = MessageDispatch.Attachment(type: .file, id: "large", name: "large.dat", mimeType: "application/octet-stream",
                                              sizeBytes: 52_428_801)
        let encoded = try object(large)
        XCTAssertEqual(encoded["sizeBytes"] as? Int, 52_428_800)
        let restored: MessageDispatch.Attachment = try decode(encoded)
        XCTAssertEqual(restored, large)
    }
}
