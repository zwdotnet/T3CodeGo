import XCTest

final class ChatComponentTests: XCTestCase {
    func testPreviewContainsSelectableProseAndSwiftCode() throws {
        let message = try XCTUnwrap(PreviewConversation.standard.messages.last)
        guard case .answer(_, let text, let steps) = message else {
            return XCTFail("预览末条应为含代码的回复")
        }
        let blocks = MarkdownParser.parse(text)
        XCTAssertEqual(blocks.count, 3)
        guard blocks.count == 3, case .paragraph = blocks[0],
              case .codeBlock(_, let language, let code) = blocks[1],
              case .paragraph = blocks[2] else { return XCTFail("正文和代码块边界错误") }
        XCTAssertEqual(language, "swift")
        XCTAssertTrue(code.contains("seen.insert($0).inserted"))
        XCTAssertEqual(steps.count, 2)
    }

    func testLongPreviewHasUniqueIDsAndRepeatableScrollTargets() throws {
        let messages = PreviewConversation.long.messages
        XCTAssertEqual(messages.count, 220)
        XCTAssertEqual(Set(messages.map(\.id)).count, messages.count)
        let id = try XCTUnwrap(messages.first?.id)
        let first = ScrollToMessageRequest(token: 1, messageId: id, animated: false)
        let again = ScrollToMessageRequest(token: 2, messageId: id, animated: false)
        XCTAssertEqual(first.messageId, again.messageId)
        XCTAssertNotEqual(first, again)
    }
}
