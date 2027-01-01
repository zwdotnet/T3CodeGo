import SwiftUI
import T3ClientCore
import UIKit

/// 以同一份字形宽度和行高计算 PTY 网格与实际排版。只读时可以横向查看电脑上的宽行。
struct TerminalOutput: UIViewRepresentable {
    let text: TerminalText
    private static let font = UIFont.monospacedSystemFont(ofSize: 13, weight: .regular)
    private static let inset: CGFloat = 10
    private static let lineHeight = ceil(font.lineHeight)
    private static let palette: [UIColor] = [
        .systemGray, .systemRed, .systemGreen, .systemYellow, .systemBlue, .systemPurple, .systemTeal, .lightGray,
        .systemGray2, .systemPink, .systemMint, .systemYellow, .systemCyan, .systemIndigo, .cyan, .white
    ]

    static func grid(_ size: CGSize) -> TerminalGrid {
        let width = ("M" as NSString).size(withAttributes: [.font: font]).width
        return TerminalGrid(cols: Int((size.width - inset * 2) / width), rows: Int((size.height - inset * 2) / lineHeight))
    }

    final class Coordinator {
        var rendered: UUID?
        var discardedLines = 0
    }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.backgroundColor = UIColor(white: 0.085, alpha: 1)
        view.overrideUserInterfaceStyle = .dark
        view.isEditable = false
        view.isSelectable = true
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.alwaysBounceVertical = true
        view.keyboardDismissMode = .onDrag
        view.textContainerInset = UIEdgeInsets(top: Self.inset, left: Self.inset, bottom: Self.inset, right: Self.inset)
        view.textContainer.lineFragmentPadding = 0
        view.textContainer.widthTracksTextView = false
        view.textContainer.size = CGSize(width: 65536, height: CGFloat.greatestFiniteMagnitude)
        view.accessibilityIdentifier = "terminal.output"
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        guard context.coordinator.rendered != text.id else { return }
        context.coordinator.rendered = text.id
        let previous = view.contentOffset
        let followsEnd = !view.isDragging && !view.isDecelerating && (view.text.isEmpty ||
            previous.y + view.bounds.height >= view.contentSize.height - Self.lineHeight * 2)
        let paragraph = NSMutableParagraphStyle()
        paragraph.minimumLineHeight = Self.lineHeight
        paragraph.maximumLineHeight = Self.lineHeight
        let output = NSMutableAttributedString(string: text.string, attributes: [
            .font: Self.font, .foregroundColor: UIColor(white: 0.93, alpha: 1), .paragraphStyle: paragraph
        ])
        for run in text.colors { output.addAttribute(.foregroundColor, value: Self.palette[run.index], range: run.range) }
        let selection = view.selectedRange
        view.textStorage.setAttributedString(output)
        if selection.length > 0, NSMaxRange(selection) <= output.length { view.selectedRange = selection }
        view.layoutManager.ensureLayout(for: view.textContainer)
        let dropped = max(0, text.discardedLines - context.coordinator.discardedLines)
        context.coordinator.discardedLines = text.discardedLines
        let bottom = max(0, view.contentSize.height - view.bounds.height)
        let y = followsEnd ? bottom : max(0, min(bottom, previous.y - CGFloat(dropped) * Self.lineHeight))
        view.setContentOffset(CGPoint(x: previous.x, y: y), animated: false)
    }
}
