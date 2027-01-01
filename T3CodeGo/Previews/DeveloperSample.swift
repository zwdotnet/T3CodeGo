#if DEBUG && targetEnvironment(simulator)
import UIKit
@testable import T3ClientCore

enum DeveloperSample {
    static func terminal(_ target: ReviewTarget, grid: TerminalGrid, interact: Bool = false) -> TerminalScreen {
        let thread = target.scope.threadId
        let item = TerminalItem(threadId: thread, terminalId: "term-1", label: "Studio · zsh", cwd: target.cwd,
                                status: .running, pid: 100, worktreePath: nil)
        let history = """
        Studio % swift test --filter PaletteTests
        [1/3] 编译 Studio
        [2/3] 链接 PaletteTests
        [3/3] 运行色彩测试

        \u{1b}[32m✓\u{1b}[0m 晨光与山脊
        \u{1b}[32m✓\u{1b}[0m 暗色背景
        \u{1b}[32m✓\u{1b}[0m 中文资源路径
        \u{1b}[36m3 项通过\u{1b}[0m，耗时 0.12 秒

        Studio %
        """
        let size = interact ? grid : TerminalGrid(cols: 96, rows: 24)
        var buffer = TerminalBuffer(grid: size)
        buffer.append(history)
        return TerminalScreen(subscription: UUID(), items: [item], selected: item.id, interactive: interact,
                              process: interact ? UUID() : nil, status: .running, exitCode: nil, grid: size,
                              text: buffer.text, issue: nil)
    }

    static func tabs(_ target: ReviewTarget) -> [PreviewTab] {
        [PreviewTab(id: "demo", origin: "http://localhost:3000", failed: false, target: target)]
    }

    @MainActor
    static func frame() -> UIImage? {
        guard let data = try? SimulatorCapture.image(.file("D:/demo files/山景 (2).png")) else { return nil }
        return UIImage(data: data)
    }

    static let html = """
    <!doctype html><html lang="zh"><meta name="viewport" content="width=device-width, initial-scale=1">
    <style>body{font:17px -apple-system;margin:8%;color:#17322e;background:#f7f7f3}
    h1{font-size:29px}div{height:24vh;border-radius:16px;background:linear-gradient(155deg,#ceddec,#e7c8ae 60%,#688077)}
    a{display:inline-block;padding:16px 0;color:#116055}</style>
    <h1>山景色板</h1><div></div><p>晨雾 · 暖沙 · 松绿</p>
    <a href="https://external.example/">测试跨源跳转</a></html>
    """
}
#endif
