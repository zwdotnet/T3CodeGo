import UIKit
import XCTest

final class T3CodeGoUITests: XCTestCase {
    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    @MainActor
    func testInvalidPairingLinkAndCancellation() {
        let app = XCUIApplication()
        app.launch()
        let add = app.buttons["home.pair"]
        waitForTap(add)
        add.tap()
        let field = app.secureTextFields["pair.link"]
        waitForTap(field)
        field.tap()
        field.typeText("invalid")
        app.buttons["pair.test"].tap()
        XCTAssertTrue(app.staticTexts["pair.error"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["pair.confirm"].exists)
        app.buttons["pair.cancel"].tap()
        waitForTap(add)
        add.tap()
        waitForTap(field)
        XCTAssertFalse(app.buttons["pair.test"].isEnabled)
        XCTAssertFalse(app.staticTexts["pair.error"].exists)
        app.buttons["pair.cancel"].tap()
        waitForTap(add)
    }

    @MainActor
    func testCandidatePairingAndOffline() {
        executionTimeAllowance = 240
        let app = XCUIApplication()
        app.launchEnvironment["T3GO_CAPTURE_SCENE"] = "pairing"
        app.launch()
        let pair = app.buttons["home.pair"]
        waitForTap(pair)
        pair.tap()
        let confirm = app.buttons["pair.confirm"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 8))
        if !confirm.isHittable { app.swipeUp() }
        waitForTap(confirm)
        XCTAssertFalse(app.secureTextFields["pair.link"].exists)
        capture("iphone-pairing")

        app.terminate()
        app.launchEnvironment["T3GO_CAPTURE_SCENE"] = "offline"
        app.launch()
        let verify = app.buttons["composer.verify"]
        XCTAssertTrue(verify.waitForExistence(timeout: 12))
        XCTAssertFalse(verify.isEnabled)
        let send = app.buttons["composer.send"]
        XCTAssertTrue(send.exists)
        XCTAssertFalse(send.isEnabled)
        waitForTap(app.textViews["composer.input"])
        capture("iphone-offline")
    }

    @MainActor
    func testCandidateWorkspace() {
        let pad = UIDevice.current.userInterfaceIdiom == .pad
        executionTimeAllowance = pad ? 420 : 600
        let device = pad ? "ipad" : "iphone"
        let app = XCUIApplication()
        app.launchEnvironment["T3GO_CAPTURE_SCENE"] = "connected"
        // 横屏工作区从第一帧就使用目标宽度，冷启动期间避免同时改变布局和查询控件。
        defer { XCUIDevice.shared.orientation = .portrait }
        if pad { XCUIDevice.shared.orientation = .landscapeLeft }
        app.launch()
        let input = app.textViews["composer.input"]
        if pad {
            XCTAssertTrue(input.waitForExistence(timeout: 120), "工作区未完成首次加载")
            print("M5_WORKSPACE ipad \(app.frame)")
            XCTAssertGreaterThan(app.frame.width, app.frame.height)
        } else {
            XCUIDevice.shared.orientation = .portrait
        }
        waitForTap(input)
        let draft = input.value as? String
        XCTAssertEqual(draft, "再检查一下空列表的情况。")
        waitForTap(app.buttons["composer.interrupt"])
        waitForTap(app.buttons["composer.queue"])
        let process = app.buttons["chat.process.1:ttool"]
        waitForTap(process)
        process.tap()
        waitForTap(app.buttons["chat.step.1:ttool"])
        if !app.buttons["chat.code.copy"].isHittable { app.collectionViews["chat.timeline"].swipeDown() }
        waitForTap(app.buttons["chat.code.copy"])
        capture(device + "-streaming")

        let requests = app.buttons["interactions.requests"]
        waitForTap(requests)
        requests.tap()
        waitForTap(app.buttons["approval.check.accept"])
        waitForTap(app.buttons["approval.check.decline"])
        capture(device + "-approval")
        if !pad {
            let option = app.buttons["question.ask.size.0"]
            if !option.isHittable { app.swipeUp() }
            waitForTap(option)
            option.tap()
            let submit = app.buttons["question.submit.ask"]
            if !submit.isHittable { app.swipeUp() }
            waitForTap(submit)
            capture("iphone-question")
        }
        let done = app.buttons["interactions.done"]
        waitForTap(done)
        done.tap()
        if pad {
            XCTAssertFalse(app.buttons["navigation.drawer"].exists)
            let thread = app.buttons["thread.t"]
            waitForTap(thread)
            XCTAssertLessThan(thread.frame.maxX, input.frame.minX)
            checkFolders(app)
            waitForTap(input)
            XCTAssertEqual(app.staticTexts["navigation.title"].label, "修复列表滚动位置")
            XCTAssertEqual(input.value as? String, draft)
        } else {
            let queue = app.buttons["interactions.queue"]
            waitForTap(queue)
            queue.tap()
            let edit = app.buttons["queue.edit.queued"]
            waitForTap(edit)
            waitForTap(app.buttons["queue.cancel.queued"])
            edit.tap()
            waitForTap(app.textViews["queue.input.queued"])
            XCTAssertTrue(app.buttons["queue.save.queued"].exists)
            capture("iphone-queue-edit")
            done.tap()
            let model = app.buttons["composer.model"]
            waitForTap(model)
            model.tap()
            waitForTap(app.buttons["options.done"])
            waitForTap(app.buttons["options.model.local.studio-mini"])
            capture("iphone-models")
            app.buttons["options.done"].tap()
            let drawer = app.buttons["navigation.drawer"]
            waitForTap(drawer)
            // 在同一段工作区录屏中保留松手回落和点选切换，比较输入栏、标题和气泡的位移。
            let title = app.staticTexts["navigation.title"]
            let origin = title.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            let end = origin.withOffset(CGVector(dx: app.frame.width * 0.16, dy: 0))
            origin.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.2)
            waitForTap(drawer)
            drawer.tap()
            waitForTap(app.buttons["project.p"])
            waitForTap(app.buttons["thread.t"])
            capture("iphone-projects")
            checkFolders(app)
            app.buttons["thread.t"].tap()
            waitForTap(input)
            XCTAssertEqual(title.label, "修复列表滚动位置")
            XCTAssertEqual(input.value as? String, draft)
            XCTAssertTrue(app.buttons["interactions.requests"].exists)
        }
    }

    // 将系统键盘与各面板从长工作区流程拆开，失败时只需重新选取对应入口。
    @MainActor
    func testCandidateHomeAndSettings() {
        guard UIDevice.current.userInterfaceIdiom == .phone else { return }
        executionTimeAllowance = 240
        let app = XCUIApplication()
        app.launchEnvironment["T3GO_CAPTURE_SCENE"] = "pairing"
        app.launch()
        waitForTap(app.buttons["home.pair"])
        XCTAssertFalse(app.buttons["home.preview"].exists)
        capture("iphone-home")
        app.terminate()

        openConnectedDrawer(app)
        let settings = app.buttons["sidebar.settings"]
        waitForTap(settings)
        settings.tap()
        let done = app.buttons["settings.done"]
        waitForTap(done)
        capture("iphone-settings")
        done.tap()
        waitForTap(settings)
    }

    @MainActor
    func testCandidateNewThread() {
        guard UIDevice.current.userInterfaceIdiom == .phone else { return }
        executionTimeAllowance = 240
        let app = XCUIApplication()
        openConnectedDrawer(app)
        let new = app.buttons["project.new.p"]
        waitForTap(new)
        new.tap()
        let close = app.buttons["new.close"]
        waitForTap(close)
        XCTAssertTrue(app.buttons["composer.send"].waitForExistence(timeout: 25))
        capture("iphone-new")
        close.tap()
        let drawer = app.buttons["navigation.drawer"]
        waitForTap(drawer)
        drawer.tap()
        let fork = app.buttons["thread.t2"]
        waitForTap(fork)
        fork.tap()
        let title = app.staticTexts["navigation.title"]
        wait(for: [expectation(for: NSPredicate(format: "label == '适配深色模式'"), evaluatedWith: title)], timeout: 25)
        waitForTap(app.textViews["composer.input"])
        XCTAssertFalse(app.buttons["composer.interrupt"].exists)
        capture("iphone-empty-thread")
    }

    @MainActor
    private func openConnectedDrawer(_ app: XCUIApplication) {
        app.launchEnvironment["T3GO_CAPTURE_SCENE"] = "connected"
        app.launch()
        waitForTap(app.textViews["composer.input"])
        let drawer = app.buttons["navigation.drawer"]
        waitForTap(drawer)
        drawer.tap()
    }

    @MainActor
    func testCandidateKeyboard() {
        guard UIDevice.current.userInterfaceIdiom == .pad else { return }
        executionTimeAllowance = 240
        let app = XCUIApplication()
        app.launchEnvironment["T3GO_CAPTURE_SCENE"] = "connected"
        defer { XCUIDevice.shared.orientation = .portrait }
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        let input = app.textViews["composer.input"]
        XCTAssertTrue(input.waitForExistence(timeout: 120))
        XCTAssertGreaterThan(app.frame.width, app.frame.height)
        waitForTap(input)
        let initial = input.frame.height
        input.tap()
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 30))
        input.typeText("\na\nb\nc\nd\ne\nf\ng")
        let expanded = input.frame.height
        print("M5_INPUT ipad initial=\(initial) expanded=\(expanded) editorBottom=\(input.frame.maxY) keyboardTop=\(keyboard.frame.minY)")
        capture("ipad-keyboard")
        XCTAssertGreaterThanOrEqual(initial, 36)
        XCTAssertLessThan(initial, expanded)
        XCTAssertEqual(expanded, 132, accuracy: 0.5)
        XCTAssertLessThanOrEqual(input.frame.maxY, keyboard.frame.minY)
    }

    @MainActor
    private func checkFolders(_ app: XCUIApplication) {
        let folder = app.buttons["project.p"]
        let other = app.buttons["project.p2"]
        XCTAssertFalse(app.buttons["thread.child"].exists)
        XCTAssertTrue(app.buttons["thread.t2"].exists)
        XCTAssertTrue(app.buttons["thread.a3"].exists)
        XCTAssertFalse(app.buttons["thread.a4"].exists)
        folder.tap()
        // SwiftUI 收起时会暂时保留退出行，等辅助功能树同步后再操作相邻项目。
        waitForRemoval(app.buttons["thread.t"])
        waitForTap(other)
        other.tap()
        waitForTap(app.buttons["thread.a5"])
        if UIDevice.current.userInterfaceIdiom == .pad {
            XCTAssertEqual(app.staticTexts["navigation.title"].label, "修复列表滚动位置")
            XCTAssertEqual(app.textViews["composer.input"].value as? String, "再检查一下空列表的情况。")
        }
        other.tap()
        waitForRemoval(app.buttons["thread.a5"])
        folder.tap()
        waitForTap(app.buttons["thread.t"])
        app.buttons["sidebar.archive"].tap()
        waitForTap(app.buttons["thread.t3"])
        XCTAssertFalse(app.buttons["thread.delegated"].exists)
        app.buttons["sidebar.active"].tap()
        waitForTap(app.buttons["thread.t"])
        print("M6_FOLD preserved-title-draft fork-visible children-hidden")
    }

    @MainActor
    func testSubagentThreadLink() {
        executionTimeAllowance = 300
        let pad = UIDevice.current.userInterfaceIdiom == .pad
        defer { XCUIDevice.shared.orientation = .portrait }
        XCUIDevice.shared.orientation = pad ? .landscapeLeft : .portrait
        let app = XCUIApplication()
        app.launchEnvironment["T3GO_CAPTURE_SCENE"] = "threadLinks"
        app.launch()
        let link = textView(in: app, containing: "查看页码检查进度")
        XCTAssertTrue(link.waitForExistence(timeout: 120))
        let input = app.textViews["composer.input"]
        waitForTap(input)
        let draft = input.value as? String
        XCTAssertEqual(draft, "再检查一下空列表的情况。")
        // 正文用可划词的 UITextView，点首行文字，避开右侧留白。
        link.coordinate(withNormalizedOffset: CGVector(dx: 0.06, dy: 0.5)).tap()
        let parent = app.buttons["thread.parent"]
        waitForTap(parent)
        XCTAssertEqual(app.staticTexts["navigation.title"].label, "检查页码")
        XCTAssertTrue(textView(in: app, containing: "目录页码已逐项核对").waitForExistence(timeout: 10))
        XCTAssertFalse(app.alerts["无法打开文件"].exists)
        capture(pad ? "ipad-subagent" : "iphone-subagent")
        parent.tap()
        waitForRemoval(parent)
        XCTAssertTrue(link.waitForExistence(timeout: 10))
        waitForTap(input)
        XCTAssertEqual(app.staticTexts["navigation.title"].label, "检查目录")
        XCTAssertEqual(input.value as? String, draft)
    }

    @MainActor
    func testCandidateAttention() {
        executionTimeAllowance = 720
        let pad = UIDevice.current.userInterfaceIdiom == .pad
        defer { XCUIDevice.shared.orientation = .portrait }
        XCUIDevice.shared.orientation = pad ? .landscapeLeft : .portrait
        let app = XCUIApplication()
        app.launchEnvironment["T3GO_CAPTURE_SCENE"] = "attention"
        app.launch()
        let times = app.staticTexts.matching(identifier: "chat.reply.time")
        XCTAssertTrue(times.firstMatch.waitForExistence(timeout: 150))
        XCTAssertEqual(times.count, 1)
        XCTAssertEqual(app.buttons.matching(identifier: "chat.reply.copy").count, 1)
        XCTAssertEqual(app.buttons.matching(identifier: "chat.reply.select").count, 1)
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "label == '分享回复'")).count, 1)
        let images = app.buttons.matching(identifier: "chat.tool.image")
        XCTAssertTrue(images.element(boundBy: 1).waitForExistence(timeout: 90))
        if pad {
            let running = app.buttons["attention.thread.t2"]
            let finished = app.buttons["attention.thread.book"]
            XCTAssertTrue(finished.waitForExistence(timeout: 90))
            waitForRemoval(app.buttons["attention.thread.t"])
            XCTAssertLessThan(running.frame.minY, finished.frame.minY)
            capture("ipad-attention")
            finished.tap()
            XCTAssertTrue(app.buttons["thread.book"].waitForExistence(timeout: 120))
            XCTAssertFalse(finished.exists)
            XCTAssertEqual(app.staticTexts["navigation.title"].label, "校对画册目录")
            capture("ipad-read")
        } else {
            capture("iphone-stages")
            app.buttons["navigation.drawer"].tap()
            let section = app.buttons["sidebar.attention"]
            XCTAssertTrue(section.waitForExistence(timeout: 90))
            capture("iphone-attention")
            section.tap()
            waitForRemoval(app.buttons["attention.thread.book"])
            app.buttons["thread.t"].tap()
        }
    }

    @MainActor
    func testCandidateDeveloperTools() {
        executionTimeAllowance = 420
        let pad = UIDevice.current.userInterfaceIdiom == .pad
        let device = pad ? "ipad" : "iphone"
        defer { XCUIDevice.shared.orientation = .portrait }
        XCUIDevice.shared.orientation = pad ? .landscapeLeft : .portrait
        let app = XCUIApplication()
        app.launchEnvironment["T3GO_CAPTURE_SCENE"] = "tools"
        app.launch()
        let more = app.buttons["navigation.more"]
        XCTAssertTrue(more.waitForExistence(timeout: 150))
        func tap(_ button: XCUIElement) {
            waitForTap(button)
            button.tap()
        }
        func open(_ name: String, label: String) {
            XCTAssertTrue(more.waitForExistence(timeout: 25))
            let frame = more.frame
            XCTAssertFalse(frame.isEmpty)
            app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: frame.midX, dy: frame.midY)).tap()
            tap(app.buttons.matching(NSPredicate(format: "identifier == %@ OR label == %@", name, label)).firstMatch)
        }
        open("navigation.terminal", label: "终端")
        waitForTap(app.buttons["terminal.mode"])
        XCTAssertTrue(textView(in: app, containing: "中文资源路径").waitForExistence(timeout: 25))
        XCTAssertFalse(app.textFields["terminal.input"].exists)
        capture(device + "-terminal-read")
        tap(app.buttons["terminal.mode"])
        waitForTap(app.textFields["terminal.input"])
        capture(device + "-terminal-interact")
        let done = app.buttons["terminal.done"]
        tap(done)
        waitForRemoval(done)
        open("navigation.webPreview", label: "网页预览")
        waitForTap(app.buttons["preview.tab.0"])
        capture(device + "-preview-tabs")
        tap(app.segmentedControls.buttons["手机直连"].firstMatch)
        tap(app.buttons["preview.open"])
        let link = app.webViews.links["测试跨源跳转"].firstMatch
        waitForTap(link)
        capture(device + "-preview-web")
        tap(link)
        XCTAssertTrue(app.descendants(matching: .any)["preview.issue"].firstMatch.waitForExistence(timeout: 25))
        XCTAssertFalse(app.webViews.firstMatch.exists)
        capture(device + "-preview-blocked")
        tap(app.buttons["preview.done"])
        XCTAssertTrue(more.waitForExistence(timeout: 30))
    }

    @MainActor
    func testCandidateCodeReview() {
        executionTimeAllowance = 480
        let pad = UIDevice.current.userInterfaceIdiom == .pad
        let device = pad ? "ipad" : "iphone"
        defer { XCUIDevice.shared.orientation = .portrait }
        XCUIDevice.shared.orientation = pad ? .landscapeLeft : .portrait
        let app = XCUIApplication()
        app.launchEnvironment["T3GO_CAPTURE_SCENE"] = "review"
        app.launch()
        let more = app.buttons["navigation.more"]
        XCTAssertTrue(more.waitForExistence(timeout: 150))
        func openMenu(_ button: XCUIElement) {
            // SwiftUI Menu 的标签与系统按钮共享一个框，XCTest 可能只把命中归给后者。
            XCTAssertTrue(button.waitForExistence(timeout: 25))
            XCTAssertTrue(button.isEnabled)
            let frame = button.frame
            XCTAssertFalse(frame.isEmpty)
            app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: frame.midX, dy: frame.midY)).tap()
        }
        func tap(_ button: XCUIElement) {
            waitForTap(button)
            button.tap()
        }
        func tab(_ label: String) { tap(app.segmentedControls.buttons[label].firstMatch) }
        func closeDetail() {
            let close = app.buttons["review.closeDetail"]
            tap(close)
            waitForRemoval(close)
        }
        openMenu(more)
        tap(app.buttons.matching(NSPredicate(format: "identifier == 'navigation.review' OR label == '代码审阅'")).firstMatch)
        let patch = app.buttons["review.patch.0"]
        waitForTap(patch)
        XCTAssertFalse(app.buttons["review.patch.1"].exists)
        capture(device + "-review-turn")
        tap(patch)
        waitForTap(app.buttons["review.currentFile"])
        capture(device + "-review-patch")
        closeDetail()
        openMenu(app.buttons["review.range"])
        tap(app.buttons["整个会话"].firstMatch)
        waitForTap(app.buttons["review.patch.1"])
        capture(device + "-review-thread")
        tab("文件")
        let log = app.buttons["review.entry.渲染日志.txt"]
        waitForTap(log)
        capture(device + "-review-files")
        tap(log)
        waitForTap(app.buttons["review.original"])
        XCTAssertTrue(app.descendants(matching: .any)["review.truncated"].firstMatch.exists)
        capture(device + "-review-large")
        closeDetail()
        tab("Git")
        waitForTap(app.buttons["review.change.界面/预览.swift"])
        capture(device + "-review-git")
        tab("工作树")
        let checkout = app.buttons["review.worktree.feature/export"]
        waitForTap(checkout)
        capture(device + "-review-trees")
        tap(checkout)
        waitForTap(app.buttons["review.confirm"])
        capture(device + "-review-binding")
        closeDetail()
        tap(app.buttons["review.done"])
        XCTAssertTrue(more.waitForExistence(timeout: 30))
    }

    @MainActor
    func testCandidateNotifications() {
        executionTimeAllowance = 360
        let pad = UIDevice.current.userInterfaceIdiom == .pad
        let device = pad ? "ipad" : "iphone"
        defer { XCUIDevice.shared.orientation = .portrait }
        XCUIDevice.shared.orientation = pad ? .landscapeLeft : .portrait
        let app = XCUIApplication()
        app.launchEnvironment["T3GO_CAPTURE_SCENE"] = "notifications"
        app.launch()
        let done = app.buttons["interactions.done"]
        XCTAssertTrue(done.waitForExistence(timeout: 150))
        XCTAssertTrue(app.buttons["approval.check.accept"].waitForExistence(timeout: 60))
        XCTAssertTrue(app.buttons["approval.check.decline"].isEnabled)
        XCTAssertFalse(app.buttons["approval.check.acceptForSession"].exists)
        capture(device + "-notification-request")
        done.tap()
        let title = app.staticTexts["navigation.title"]
        XCTAssertTrue(title.waitForExistence(timeout: 60))
        XCTAssertEqual(title.label, "修复列表滚动位置")
        if !pad { app.buttons["navigation.drawer"].tap() }
        let settings = app.buttons["sidebar.settings"]
        waitForTap(settings)
        settings.tap()
        let toggle = app.switches.matching(identifier: "settings.notifications").firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout: 60))
        XCTAssertTrue(toggle.isEnabled)
        XCTAssertEqual(toggle.value as? String, "0")
        capture(device + "-notification-settings")
    }

    @MainActor
    func testCandidateSidebarActivity() {
        executionTimeAllowance = 480
        let pad = UIDevice.current.userInterfaceIdiom == .pad
        let device = pad ? "ipad" : "iphone"
        defer { XCUIDevice.shared.orientation = .portrait }
        XCUIDevice.shared.orientation = pad ? .landscapeLeft : .portrait
        let app = XCUIApplication()
        app.launchEnvironment["T3GO_CAPTURE_SCENE"] = "sidebar"
        app.launch()
        let title = app.staticTexts["navigation.title"]
        let drawer = app.buttons["navigation.drawer"]
        let section = app.buttons["sidebar.attention"]
        let running = app.buttons["attention.thread.t2"]
        let finished = app.buttons["attention.thread.book"]
        let studio = app.buttons["project.p"]
        let printProject = app.buttons["project.archive"]
        let empty = app.buttons["project.empty"]

        XCTAssertTrue(app.buttons["composer.interrupt"].waitForExistence(timeout: 150))
        XCTAssertEqual(title.label, "整理色板")
        if !pad { drawer.tap() }
        XCTAssertTrue(running.waitForExistence(timeout: 90))
        XCTAssertTrue(finished.waitForExistence(timeout: 90))
        XCTAssertLessThan(section.frame.minY, running.frame.minY)
        XCTAssertLessThan(running.frame.minY, finished.frame.minY)
        XCTAssertLessThan(finished.frame.minY, app.buttons["sidebar.active"].frame.minY)
        XCTAssertLessThan(studio.frame.minY, printProject.frame.minY)
        XCTAssertLessThan(printProject.frame.minY, empty.frame.minY)
        capture(device + "-sidebar-running")

        finished.tap()
        let opened = NSPredicate(format: "label == %@", "校对画册目录")
        wait(for: [expectation(for: opened, evaluatedWith: title)], timeout: 90)
        XCTAssertTrue(app.buttons["composer.send"].waitForExistence(timeout: 90))
        if !pad { drawer.tap() }
        XCTAssertTrue(section.waitForExistence(timeout: 90))
        waitForRemoval(finished)
        XCTAssertFalse(running.exists)
        XCTAssertFalse(section.isEnabled)
        XCTAssertTrue(app.buttons["thread.book"].exists)
        XCTAssertTrue(app.buttons["thread.t2"].exists)
        XCTAssertLessThan(printProject.frame.minY, studio.frame.minY)
        XCTAssertLessThan(studio.frame.minY, empty.frame.minY)
        capture(device + "-sidebar-read")
    }

    @MainActor
    func testCandidateQueuedAttachments() throws {
        executionTimeAllowance = 720
        let pad = UIDevice.current.userInterfaceIdiom == .pad
        defer { XCUIDevice.shared.orientation = .portrait }
        XCUIDevice.shared.orientation = pad ? .landscapeLeft : .portrait
        let app = XCUIApplication()
        app.launchEnvironment["T3GO_CAPTURE_SCENE"] = "attention"
        app.launch()
        if pad {
            let running = app.buttons["attention.thread.t2"]
            XCTAssertTrue(running.waitForExistence(timeout: 180))
            XCTAssertTrue(app.buttons["composer.send"].waitForExistence(timeout: 120))
            capture("ipad-before-queue")
            running.tap()
            // 选择运行中的会话后仍能在关注栏查看进度。
            XCTAssertTrue(app.buttons["composer.interrupt"].waitForExistence(timeout: 180))
            XCTAssertTrue(app.buttons["chat.thumbnail.input"].waitForExistence(timeout: 120))
            XCTAssertTrue(running.exists)
            capture("ipad-running")
            let process = try app.buttons["chat.process.2:t2first"].snapshot()
            let sendNow = try app.buttons["inline.sendNow.next"].snapshot()
            let processCount = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'chat.process.'")).count
            XCTAssertFalse(app.staticTexts["chat.reply.time"].exists)
            XCTAssertFalse(app.buttons["chat.reply.copy"].exists)
            app.buttons["interactions.queue"].tap()
            XCTAssertTrue(app.buttons["queue.sendNow.next"].waitForExistence(timeout: 120))
            capture("ipad-send-now")
            XCTAssertEqual(processCount, 1)
            XCTAssertTrue(process.label.contains("正在执行"))
            XCTAssertLessThan(process.frame.maxY, sendNow.frame.minY)
            XCTAssertTrue(sendNow.isEnabled)
            XCTAssertTrue(app.buttons["queue.sendNow.next"].isEnabled)
            XCTAssertTrue(app.buttons["queue.edit.next"].exists)
            XCTAssertTrue(app.buttons["queue.cancel.next"].exists)
        } else {
            let more = app.buttons["composer.more"]
            XCTAssertTrue(more.waitForExistence(timeout: 150))
            more.tap()
            let photos = app.buttons["composer.photos"]
            XCTAssertTrue(photos.waitForExistence(timeout: 90))
            photos.tap()
            try selectTwoPhotos(in: app)
            let first = app.buttons["chat.thumbnail.picked-1"]
            let second = app.buttons["chat.thumbnail.picked-2"]
            XCTAssertTrue(second.waitForExistence(timeout: 150))
            XCTAssertLessThan(first.frame.minX, second.frame.minX)
            XCTAssertTrue(app.buttons["composer.send"].isEnabled)
            capture("iphone-photos")
            // 失败占位也是按钮。实际打开第二张并核对页码，才能证明缩略图确实可用。
            second.tap()
            let page = app.staticTexts["chat.image.position"]
            XCTAssertTrue(page.waitForExistence(timeout: 90))
            XCTAssertEqual(page.label, "2 / 2")
            capture("iphone-draft-preview")
        }
    }

    @MainActor
    private func selectTwoPhotos(in app: XCUIApplication) throws {
        let add = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Add' OR label BEGINSWITH '添加' OR label IN %@",
                                                    ["Done", "完成"])).firstMatch
        let cancel = app.buttons.matching(NSPredicate(format: "label IN %@", ["Cancel", "取消"])).firstMatch
        XCTAssertTrue(cancel.waitForExistence(timeout: 90) || add.exists)
        // 系统相册在「正在载入」页就有取消按钮。等同一帧里出现两张照片再操作，只点一次。
        let deadline = Date(timeIntervalSinceNow: 90)
        var pair = try photoPair(in: app.snapshot())
        while pair == nil && Date() < deadline {
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 1))
            pair = try photoPair(in: app.snapshot())
        }
        guard let pair else {
            capture("iphone-picker-unavailable")
            XCTFail("系统照片网格中找不到两张可选图片")
            return
        }
        let origin = app.coordinate(withNormalizedOffset: .zero)
        for tile in pair {
            origin.withOffset(CGVector(dx: tile.midX, dy: tile.midY)).tap()
        }
        XCTAssertTrue(add.waitForExistence(timeout: 90))
        XCTAssertTrue(add.isEnabled)
        capture("iphone-picker")
        add.tap()
    }

    @MainActor
    private func photoPair(in snapshot: XCUIElementSnapshot) -> [CGRect]? {
        let screen = snapshot.frame
        var tiles: [CGRect] = []
        var nodes = [snapshot]
        while let node = nodes.popLast() {
            nodes.append(contentsOf: node.children)
            let frame = node.frame
            guard [.image, .cell, .other, .button].contains(node.elementType),
                  frame.width > screen.width / 5, frame.width < screen.width / 2,
                  frame.minY > 80, frame.maxY < screen.maxY, abs(frame.height - frame.width) < 8,
                  !tiles.contains(where: { $0.contains(CGPoint(x: frame.midX, y: frame.midY)) }) else { continue }
            tiles.append(frame)
        }
        tiles.sort { $0.minY == $1.minY ? $0.minX < $1.minX : $0.minY < $1.minY }
        for first in tiles {
            if let second = tiles.last(where: { abs($0.midY - first.midY) < 4 && $0.minX > first.midX }) {
                return [first, second]
            }
        }
        return nil
    }

    @MainActor
    func testCandidateMedia() {
        executionTimeAllowance = 300
        let pad = UIDevice.current.userInterfaceIdiom == .pad
        defer { XCUIDevice.shared.orientation = .portrait }
        XCUIDevice.shared.orientation = pad ? .landscapeLeft : .portrait
        let app = XCUIApplication()
        app.launchEnvironment["T3GO_CAPTURE_SCENE"] = "media"
        app.launch()
        let card = app.buttons["chat.file.card"].firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 90))
        let second = app.buttons["chat.thumbnail.second"]
        let inline = app.buttons.matching(identifier: "chat.markdown.image")
        waitForTap(inline.element(boundBy: 1))
        if !second.isHittable { app.collectionViews["chat.timeline"].swipeDown() }
        waitForTap(second)
        waitForTap(card)
        if pad {
            let running = app.buttons["thread.t2"]
            let newest = app.buttons["thread.latest"]
            let selected = app.buttons["thread.t"]
            let older = app.buttons["thread.old"]
            waitForTap(older)
            XCTAssertLessThan(running.frame.minY, newest.frame.minY)
            XCTAssertLessThan(newest.frame.minY, selected.frame.minY)
            XCTAssertLessThan(selected.frame.minY, older.frame.minY)
            capture("ipad-media")
            card.tap()
            let save = app.buttons["chat.file.save"]
            waitForTap(save)
            captureDocument(in: app, name: "ipad-document")
            save.tap()
            // 系统文件选择器在单独的进程中加载，等待其按钮出现在辅助功能树中。
            let cancel = app.buttons.matching(NSPredicate(format: "label IN %@", ["Cancel", "取消"])).firstMatch
            if !cancel.waitForExistence(timeout: 20) { print("请按原图核对系统存储页") }
            capture("ipad-export")
            return
        }
        capture("iphone-media")
        second.tap()
        let close = app.buttons["chat.image.close"]
        let position = app.staticTexts["chat.image.position"]
        waitForTap(close)
        XCTAssertEqual(position.label, "2 / 2")
        capture("iphone-second")
        app.swipeRight()
        wait(for: [expectation(for: NSPredicate(format: "label == '1 / 2'"), evaluatedWith: position)], timeout: 10)
        capture("iphone-first")
        app.swipeDown()
        waitForRemoval(close)
        let firstInline = inline.element(boundBy: 0)
        waitForTap(firstInline)
        firstInline.tap()
        waitForTap(close)
        XCTAssertEqual(position.label, "1 / 2")
        app.swipeLeft()
        wait(for: [expectation(for: NSPredicate(format: "label == '2 / 2'"), evaluatedWith: position)], timeout: 10)
        capture("iphone-inline")
        close.tap()
        waitForTap(card)
        card.tap()
        waitForTap(app.buttons["chat.file.save"])
        captureDocument(in: app, name: "iphone-document")
    }

    @MainActor
    private func captureDocument(in app: XCUIApplication, name: String) {
        // Quick Look 异步渲染。部分系统只把整页暴露给辅助功能，仍需留原图复审。
        let title = NSPredicate(format: "label CONTAINS %@", "山景画册")
        let page = app.descendants(matching: .any).matching(title).firstMatch
        if !page.waitForExistence(timeout: 20) { print("请按原图核对 PDF 正文") }
        capture(name)
    }

    @MainActor
    func testCandidateChatLayout() {
        executionTimeAllowance = 240
        let pad = UIDevice.current.userInterfaceIdiom == .pad
        let device = pad ? "ipad" : "iphone"
        defer { XCUIDevice.shared.orientation = .portrait }
        XCUIDevice.shared.orientation = pad ? .landscapeLeft : .portrait
        let app = XCUIApplication()
        app.launchEnvironment["T3GO_CAPTURE_SCENE"] = "conversation"
        app.launch()
        let draft = app.buttons["chat.thumbnail.draft"]
        XCTAssertTrue(draft.waitForExistence(timeout: 90))
        let list = app.collectionViews["chat.timeline"]
        let output = app.buttons["chat.thumbnail.output"]
        let input = app.buttons["chat.thumbnail.input"]
        waitForTap(output)
        if pad || !input.isHittable { list.swipeDown() }
        waitForTap(input)
        XCTAssertGreaterThan(input.frame.minX, output.frame.maxX)
        XCTAssertEqual(list.frame.maxX - input.frame.maxX, 18, accuracy: 1)
        capture(device + "-conversation")
        let process = app.buttons["chat.process.1:tthink"]
        waitForTap(process)
        process.tap()
        let step = app.buttons["chat.step.__reasoning__"]
        waitForTap(step)
        capture(device + "-process")
        if !pad {
            step.tap()
            let done = app.buttons["chat.step.close"]
            waitForTap(done)
            let detail = app.descendants(matching: .any)["chat.step.text"].firstMatch
            XCTAssertTrue(detail.waitForExistence(timeout: 10))
            XCTAssertGreaterThan(detail.frame.height, 28)
            XCTAssertTrue(detail.label.contains("前景和太阳。") || (detail.value as? String)?.contains("前景和太阳。") == true)
            capture("iphone-reasoning-detail")
            done.tap()
        }
    }

    @MainActor
    func testCandidateConversation() {
        executionTimeAllowance = 420
        let pad = UIDevice.current.userInterfaceIdiom == .pad
        let device = pad ? "ipad" : "iphone"
        defer { XCUIDevice.shared.orientation = .portrait }
        XCUIDevice.shared.orientation = pad ? .landscapeLeft : .portrait
        let app = XCUIApplication()
        app.launchEnvironment["T3GO_CAPTURE_SCENE"] = "conversation"
        app.launch()
        let draft = app.buttons["chat.thumbnail.draft"]
        XCTAssertTrue(draft.waitForExistence(timeout: 90))
        let image = app.buttons["chat.markdown.image"]
        let output = app.buttons["chat.thumbnail.output"]
        waitForTap(image)
        XCTAssertTrue(app.staticTexts["chat.reply.time"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["chat.process.1:tcheckpoint"].exists)
        if !pad {
            image.tap()
            let close = app.buttons["chat.image.close"]
            waitForTap(close)
            capture("iphone-full-image")
            close.tap()
        }
        let drawer = app.buttons["navigation.drawer"]
        if !pad { waitForTap(drawer); drawer.tap() }
        let other = app.buttons["thread.t2"]
        waitForTap(other)
        other.tap()
        let feedback = app.staticTexts["chat.running"]
        XCTAssertTrue(feedback.waitForExistence(timeout: 20))
        XCTAssertTrue(feedback.label.contains("正在思考"))
        waitForTap(app.buttons["composer.interrupt"])
        XCTAssertFalse(draft.exists)
        capture(device + "-thinking")
        if !pad { drawer.tap() }
        let original = app.buttons["thread.t"]
        waitForTap(original)
        original.tap()
        waitForTap(draft)
        XCTAssertTrue(output.waitForExistence(timeout: 10))
        XCTAssertFalse(feedback.exists)
    }

    @MainActor
    func testCandidateChatMarkdown() {
        guard UIDevice.current.userInterfaceIdiom == .phone else { return }
        executionTimeAllowance = 240
        let app = XCUIApplication()
        app.launchEnvironment["T3GO_CAPTURE_SCENE"] = "typography"
        app.launch()
        let body = textView(in: app, containing: "renderPanorama")
        XCTAssertTrue(body.waitForExistence(timeout: 90))
        XCTAssertFalse((body.value as? String ?? "").contains("**"))
        capture("iphone-markdown")
        let model = app.buttons["composer.model"]
        waitForTap(model)
        model.tap()
        let effort = app.buttons["options.reasoning"]
        waitForTap(effort)
        XCTAssertEqual(effort.value as? String, "中")
        effort.tap()
        waitForTap(app.buttons["低"].firstMatch)
        XCTAssertFalse(app.buttons["提供方默认"].exists)
        capture("iphone-effort")
    }

    @MainActor
    func testChatPreview() {
        // Intel 模拟器首次启动较慢，单独给长对话的交互和位置测量留出时间。
        executionTimeAllowance = 420
        let app = XCUIApplication()
        let pad = UIDevice.current.userInterfaceIdiom == .pad
        let device = pad ? "ipad" : "iphone"
        defer { XCUIDevice.shared.orientation = .portrait }
        app.launchArguments.append("--preview-tests")
        app.launchEnvironment["T3GO_CAPTURE_SCENE"] = "pairing"
        if pad { XCUIDevice.shared.orientation = .landscapeLeft }
        app.launch()
        let start = app.buttons["home.pair"]
        waitForTap(start)
        let drawer = app.buttons["navigation.drawer"]
        let long = app.buttons["sidebar.long"]
        if pad {
            waitForTap(long)
            XCTAssertGreaterThan(app.frame.width, app.frame.height)
            XCTAssertFalse(drawer.exists)
            XCTAssertLessThan(long.frame.maxX, start.frame.minX)
        } else {
            waitForTap(drawer)
            XCTAssertGreaterThan(app.frame.height, app.frame.width)
        }
        let orientation = pad ? "landscape" : "portrait"
        print("T04_DEVICE \(device) \(UIDevice.current.systemVersion) \(orientation) \(app.frame)")
        if !pad { drawer.tap() }
        let standard = app.buttons["sidebar.standard"]
        waitForTap(standard)
        standard.tap()
        let list = app.collectionViews["chat.timeline"]
        XCTAssertTrue(list.waitForExistence(timeout: 8))
        let code = textView(in: app, containing: "seen.insert($0).inserted")
        XCTAssertTrue(code.waitForExistence(timeout: 8))
        let copy = app.buttons["chat.code.copy"]
        waitForTap(copy)
        XCTAssertEqual(copy.label, "复制代码")
        capture(device + "-standard")
        // tap() 等待界面空闲后，1.6 秒的反馈可能已经消失。CI 直接核对模拟器剪贴板。
        copy.tap()
        let title = app.staticTexts["navigation.title"]
        if !pad {
            measureProcess(in: app, prefix: "")
            // 从导航区发起抽屉手势，避开支持横向滚动与划词的代码区。
            let origin = title.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            let end = origin.withOffset(CGVector(dx: app.frame.width * 0.44, dy: 0))
            origin.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.2)
        }
        waitForTap(long)
        long.tap()
        wait(for: [expectation(for: NSPredicate(format: "label == '长对话预览'"), evaluatedWith: title)], timeout: 6)
        waitForTap(copy)
        XCTAssertTrue(list.isHittable)
        if !pad { measureProcess(in: app, prefix: "LONG_CHAT_") }
        capture(device + "-long")

        let first = textView(in: app, containing: "第 1 组：")
        let bottom = app.buttons["chat.bottom"]
        app.buttons["chat.first"].tap()
        waitForTap(first)
        XCTAssertFalse(code.exists && code.isHittable)
        waitForTap(bottom)
        bottom.tap()
        waitForTap(code)
        XCTAssertFalse(first.exists && first.isHittable)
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
        XCTAssertTrue(app.buttons["home.pair"].waitForExistence(timeout: 15))
        if app.buttons["navigation.drawer"].exists { app.buttons["navigation.drawer"].tap() }
        let settings = app.buttons["sidebar.settings"]
        waitForTap(settings)
        settings.tap()
        let about = app.descendants(matching: .any).matching(identifier: "settings.about").firstMatch
        if !about.isHittable { app.swipeUp() }
        waitForTap(about)
        about.tap()
        let storage = app.buttons["settings.storage"]
        waitForTap(storage)
        storage.tap()
        XCTAssertTrue(app.staticTexts["dev.t3codego.app"].waitForExistence(timeout: 6))
        let version = app.staticTexts["host.version"]
        XCTAssertTrue(version.exists)
        XCTAssertNotNil(version.label.range(of: #"^v[0-9]+(\.[0-9]+){1,2} \([0-9]+\)$"#,
                                            options: .regularExpression))
        XCTAssertTrue(app.staticTexts["Documents/Logs/t3codego.log"].exists)
    }

    @MainActor
    private func measureProcess(in app: XCUIApplication, prefix: String) {
        let toggle = app.buttons["chat.process"]
        let body = textView(in: app, containing: "按 ID 去重")
        waitForTap(toggle)
        waitForTap(body)
        let step = app.buttons["chat.step.__reasoning__"]
        for expanding in [true, false] {
            let before = toggle.frame.minY
            let bodyBefore = body.frame.minY
            toggle.tap()
            let expected = NSPredicate(format: expanding ? "exists == true" : "exists == false")
            wait(for: [expectation(for: expected, evaluatedWith: step)], timeout: 5)
            XCTAssertTrue(toggle.isHittable && body.isHittable)
            let after = toggle.frame.minY
            let bodyAfter = body.frame.minY
            let metric = prefix + (expanding ? "PROCESS_TOGGLE_Y" : "PROCESS_COLLAPSE_Y")
            print("\(metric) before=\(before) after=\(after) delta=\(after - before) bodyDelta=\(bodyAfter - bodyBefore) bodyBefore=\(bodyBefore) bodyAfter=\(bodyAfter)")
            XCTAssertEqual(after, before)
            XCTAssertEqual(bodyAfter, bodyBefore)
            if expanding && prefix.isEmpty { capture("iphone-expanded") }
        }
    }

    @MainActor
    private func waitForTap(_ element: XCUIElement) {
        let ready = NSPredicate(format: "exists == true AND isHittable == true AND isEnabled == true")
        // Intel 云端一次完整的存在、命中和启用查询可能超过 8 秒。条件满足即返回。
        wait(for: [expectation(for: ready, evaluatedWith: element)], timeout: 25)
    }

    @MainActor
    private func waitForRemoval(_ element: XCUIElement) {
        let removed = NSPredicate(format: "exists == false")
        wait(for: [expectation(for: removed, evaluatedWith: element)], timeout: 25)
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
