import AgentAppCore
import SwiftUI
import UIKit
import XCTest

final class ComposerInputTests: XCTestCase {
    @MainActor
    func testNativeMultilineHeightAndTextAfterWidthChange() async {
        let screen = UIScreen.main.bounds
        let pad = UIDevice.current.userInterfaceIdiom == .pad
        let width = pad ? max(screen.width, screen.height) - 320 : min(screen.width, screen.height)
        var height: CGFloat = 36
        var content = ""
        let input = MessageEditor(text: Binding(get: { content }, set: { content = $0 }),
                                  height: Binding(get: { height }, set: { height = $0 }),
                                  composing: .constant(false), theme: AppTheme(isDark: !pad))
        let coordinator = input.makeCoordinator()
        let view = input.makeEditor(coordinator: coordinator)
        view.frame = CGRect(x: 0, y: 0, width: width - 106, height: height)
        let long = String(repeating: "多行输入\n", count: 12)
        view.text = long
        view.delegate?.textViewDidChange?(view)
        await flushHeight()
        XCTAssertEqual(content, long)
        XCTAssertEqual(height, 132)
        XCTAssertTrue(view.isScrollEnabled && view.showsVerticalScrollIndicator)
        let expanded = height
        view.frame.size = CGSize(width: width - 142, height: height)
        view.layoutIfNeeded()
        view.text = "fixture"
        view.delegate?.textViewDidChange?(view)
        await flushHeight()
        XCTAssertEqual(content, "fixture")
        XCTAssertGreaterThanOrEqual(height, 36)
        XCTAssertLessThan(height, expanded)
        XCTAssertFalse(view.showsVerticalScrollIndicator)
        print("M3_INPUT \(pad ? "ipad" : "iphone") width=\(width) expanded=\(expanded) collapsed=\(height)")
    }

    private func flushHeight() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }
}
