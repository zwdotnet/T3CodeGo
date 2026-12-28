import UIKit
import XCTest

final class T3CodeGoUITests: XCTestCase {
    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    @MainActor
    func testChatPreview() {
        let app = XCUIApplication()
        let pad = UIDevice.current.userInterfaceIdiom == .pad
        let device = pad ? "ipad" : "iphone"
        defer { XCUIDevice.shared.orientation = .portrait }
        app.launch()
        XCUIDevice.shared.orientation = pad ? .landscapeLeft : .portrait
        let start = app.buttons["home.preview"]
        XCTAssertTrue(start.waitForExistence(timeout: 15))
        let drawer = app.buttons["navigation.drawer"]
        let long = app.buttons["sidebar.long"]
        if pad {
            XCTAssertGreaterThan(app.frame.width, app.frame.height)
            XCTAssertFalse(drawer.exists)
            waitForTap(long)
            XCTAssertLessThan(long.frame.maxX, start.frame.minX)
        } else {
            waitForTap(drawer)
        }
        print("T04_DEVICE \(device) \(UIDevice.current.systemVersion) \(app.frame)")
        start.tap()
        let list = app.collectionViews["chat.timeline"]
        XCTAssertTrue(list.waitForExistence(timeout: 8))
        let code = textView(in: app, containing: "seen.insert($0).inserted")
        XCTAssertTrue(code.waitForExistence(timeout: 8))
        let copy = app.buttons["chat.code.copy"]
        waitForTap(copy)
        capture(device + "-standard")
        copy.tap()
        wait(for: [expectation(for: NSPredicate(format: "label CONTAINS '已复制'"),
                               evaluatedWith: copy)], timeout: 4)
        if !pad {
            measureProcess(in: app, prefix: "")
            app.swipeRight()
        }
        waitForTap(long)
        long.tap()
        let title = app.staticTexts["navigation.title"]
        wait(for: [expectation(for: NSPredicate(format: "label == '长对话预览'"), evaluatedWith: title)], timeout: 6)
        waitForTap(copy)
        XCTAssertGreaterThan(list.cells.count, 0)
        XCTAssertLessThan(list.cells.count, 220)
        if !pad { measureProcess(in: app, prefix: "LONG_CHAT_") }
        capture(device + "-long")

        let first = textView(in: app, containing: "第 1 组：")
        let bottom = app.buttons["chat.bottom"]
        for _ in 0..<2 {
            app.buttons["chat.first"].tap()
            XCTAssertTrue(first.waitForExistence(timeout: 6))
            XCTAssertFalse(code.exists)
            waitForTap(bottom)
            bottom.tap()
            XCTAssertTrue(code.waitForExistence(timeout: 6))
            XCTAssertFalse(first.exists)
        }
        app.buttons["preview.exit"].tap()
        XCTAssertTrue(start.waitForExistence(timeout: 5))
    }

    @MainActor
    func testStorageSurvivesRelaunchAndCanBeRemoved() {
        let app = XCUIApplication()
        let create = app.buttons["storage.create"]
        let remove = app.buttons["storage.remove"]
        let verified = app.descendants(matching: .any).matching(identifier: "storage.verified").firstMatch
        openStorage(app)
        // 上次中途停止时允许仅清理自检条目。
        if !create.waitForExistence(timeout: 2), remove.exists { remove.tap() }
        waitForTap(create)
        create.tap()
        XCTAssertTrue(verified.waitForExistence(timeout: 6))
        app.terminate()
        openStorage(app)
        XCTAssertTrue(verified.waitForExistence(timeout: 6))
        capture("storage-reopened")
        remove.tap()
        XCTAssertTrue(create.waitForExistence(timeout: 6))
        app.terminate()
        openStorage(app)
        XCTAssertTrue(create.waitForExistence(timeout: 6))
        XCTAssertFalse(verified.exists)
    }

    @MainActor
    private func openStorage(_ app: XCUIApplication) {
        app.launch()
        XCTAssertTrue(app.buttons["home.preview"].waitForExistence(timeout: 15))
        if app.buttons["navigation.drawer"].exists { app.buttons["navigation.drawer"].tap() }
        let storage = app.buttons["sidebar.storage"]
        waitForTap(storage)
        storage.tap()
        XCTAssertTrue(app.staticTexts["dev.t3codego.app"].waitForExistence(timeout: 6))
        let version = app.staticTexts["host.version"]
        XCTAssertTrue(version.exists)
        XCTAssertFalse(version.label.contains("未知"))
        XCTAssertTrue(app.staticTexts["Documents/Logs/t3codego.log"].exists)
    }

    @MainActor
    private func measureProcess(in app: XCUIApplication, prefix: String) {
        let toggle = app.buttons["chat.process"]
        let body = textView(in: app, containing: "按 ID 去重")
        waitForTap(toggle)
        XCTAssertTrue(body.waitForExistence(timeout: 5))
        let step = app.staticTexts["比对相邻两页的 ID"]
        for expanding in [true, false] {
            let before = toggle.frame.minY
            let bodyBefore = body.frame.minY
            toggle.tap()
            let expected = NSPredicate(format: expanding ? "exists == true" : "exists == false")
            wait(for: [expectation(for: expected, evaluatedWith: step)], timeout: 5)
            let after = toggle.frame.minY
            let bodyAfter = body.frame.minY
            let metric = prefix + (expanding ? "PROCESS_TOGGLE_Y" : "PROCESS_COLLAPSE_Y")
            print("\(metric) before=\(before) after=\(after) delta=\(after - before) bodyDelta=\(bodyAfter - bodyBefore) bodyBefore=\(bodyBefore) bodyAfter=\(bodyAfter)")
            XCTAssertEqual(after, before)
            XCTAssertEqual(bodyAfter, bodyBefore)
        }
    }

    @MainActor
    private func waitForTap(_ element: XCUIElement) {
        let ready = NSPredicate(format: "exists == true AND hittable == true AND enabled == true")
        wait(for: [expectation(for: ready, evaluatedWith: element)], timeout: 8)
    }

    @MainActor
    private func textView(in app: XCUIApplication, containing text: String) -> XCUIElement {
        app.textViews.matching(NSPredicate(format: "value CONTAINS %@ OR label CONTAINS %@", text, text)).firstMatch
    }

    @MainActor
    private func capture(_ name: String) {
        let attachment = XCTAttachment(data: XCUIScreen.main.screenshot().pngRepresentation,
                                       uniformTypeIdentifier: "public.png")
        attachment.name = name + ".png"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
