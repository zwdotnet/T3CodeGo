import SwiftUI
import UIKit
import XCTest

final class ChatLayoutTests: XCTestCase {
    @MainActor
    func testLongListLimitsLayoutToViewportAndResetsMeasurementsOnSwitch() async throws {
        let layout = AnchorPreservingChatLayout()
        let list = UICollectionView(frame: CGRect(x: 0, y: 0, width: 390, height: 598),
                                    collectionViewLayout: layout)
        let rows = PreviewConversation.long.messages.map { message in
            ChatListRowDescriptor(id: message.id, contentSignature: 1, estimatedHeight: 44, topSpacing: 6) {
                XCTFail("计算布局时不应创建消息视图")
                return AnyView(EmptyView())
            }
        }
        layout.updateItems(rows)
        let viewport = list.bounds.offsetBy(dx: 0, dy: 5_001)
        let visible = try XCTUnwrap(layout.layoutAttributesForElements(in: viewport))
        XCTAssertEqual(visible.map(\.indexPath.item), Array(100...111))
        XCTAssertEqual(layout.collectionViewContentSize.width, list.bounds.width)
        XCTAssertEqual(layout.collectionViewContentSize.height, 10_994)

        // 视口上方一条消息变高，当前首条应只移动相应差值。另一会话可复用相同 ID。
        let delta = layout.setExactHeight(90, forId: rows[5].id)
        XCTAssertEqual(delta, 46)
        layout.updateItems(rows)
        XCTAssertEqual(layout.frame(forId: rows[100].id)?.minY, 5_000 + delta)
        layout.updateItems(rows, clearCache: true)
        XCTAssertEqual(layout.frame(forId: rows[100].id)?.minY, 5_000)
    }
}
