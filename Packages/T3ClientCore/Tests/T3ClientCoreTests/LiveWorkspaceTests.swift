import Foundation
import XCTest
@testable import T3ClientCore

final class LiveWorkspaceTests: XCTestCase {
    func testNetworkRestoredResubscribesFromBothAppliedSequences() async throws {
        let host = TestHost()
        let vault = TestVault()
        let service = T3Service(transport: host, proofs: TestProofs(), now: { Date(timeIntervalSince1970: 100) })
        let link = try PairingLink("https://desktop.example/office/pair#token=" + UUID().uuidString)
        let authorization = try await service.authorize(service.inspect(link), access: .readOnly)
        try authorization.persist(in: vault)
        let session = EnvironmentSession(profile: authorization.profile, vault: vault, service: service)
        let shell = try await session.shell().snapshot
        let thread = try XCTUnwrap(shell.archivedThreads.first)
        let snapshot = try await session.thread(thread).snapshot
        let timeline = ThreadTimeline(snapshot: snapshot)
        let workspace = LiveWorkspace(session: session, shell: shell, timeline: timeline) { _ in ReplaySocket() }
        let started = expectation(description: "首次同步")
        let resumed = expectation(description: "换连接后按各自序号继续回放")
        let listener = Task {
            try await workspace.run { update in
                guard update.phase == .synchronized else { return }
                XCTAssertEqual(update.timeline?.windowID, timeline.windowID)
                if update.shell.snapshotSequence == 96 {
                    XCTAssertEqual(update.timeline?.sequence, 12)
                    started.fulfill()
                } else {
                    XCTAssertEqual(update.shell.snapshotSequence, 104)
                    XCTAssertEqual(update.timeline?.sequence, 19)
                    resumed.fulfill()
                }
            }
        }
        await fulfillment(of: [started], timeout: 3)
        await workspace.networkRestored()
        await fulfillment(of: [resumed], timeout: 3)
        listener.cancel()
        do { try await listener.value } catch is CancellationError {}
        let counts = await host.counts
        XCTAssertEqual(counts.shells, 1)
    }
}

/// 两条流分别在客户端请求的起点上推进 8 和 7。错误地复用初始序号会重复首次结果。
private struct ReplaySocket: RPCSocket {
    private let incoming = AsyncStream<Data>.makeStream()

    func send(_ data: Data) async throws {
        let frame = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        guard frame["_tag"] as? String == "Request" else { return }
        let payload = try XCTUnwrap(frame["payload"] as? [String: Any])
        let after = try XCTUnwrap(payload["afterSequence"] as? Int)
        let id = try XCTUnwrap(frame["id"] as? String)
        let value: [String: Any]
        if frame["tag"] as? String == SubscribeShell.method {
            value = ["kind": "cursor", "sequence": after + 8]
        } else {
            XCTAssertEqual(frame["tag"] as? String, SubscribeThread.method)
            XCTAssertEqual(payload["threadId"] as? String, "t2")
            value = ["kind": "unknown-event", "eventType": "fixture", "sequence": after + 7]
        }
        let chunk: [String: Any] = ["_tag": "Chunk", "requestId": id, "values": [value, ["kind": "synchronized"]]]
        incoming.continuation.yield(try JSONSerialization.data(withJSONObject: chunk))
    }

    func receive() async throws -> Data {
        var iterator = incoming.stream.makeAsyncIterator()
        guard let data = await iterator.next() else { throw T3Error.network }
        return data
    }

    func close() { incoming.continuation.finish() }
}
