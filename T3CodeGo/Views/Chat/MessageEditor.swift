import AgentAppCore
import SwiftUI
import UIKit

/// iOS 15 原生多行输入，使用实际可用宽度测量。中文候选仍在组合时保留 UIKit 的选区。
@MainActor
struct MessageEditor: UIViewRepresentable {
    @Binding var text: String
    @Binding var height: CGFloat
    @Binding var composing: Bool
    let theme: AppTheme

    final class Editor: UITextView {
        var widthChanged: ((UITextView) -> Void)?
        private var measuredWidth: CGFloat = 0

        override func layoutSubviews() {
            super.layoutSubviews()
            guard bounds.width > 0, abs(measuredWidth - bounds.width) > 0.5 else { return }
            measuredWidth = bounds.width
            widthChanged?(self)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> Editor {
        makeEditor(coordinator: context.coordinator)
    }

    func makeEditor(coordinator: Coordinator) -> Editor {
        let view = Editor()
        view.delegate = coordinator
        view.accessibilityIdentifier = "composer.input"
        view.accessibilityLabel = "消息内容"
        view.font = theme.uiFont(16)
        view.adjustsFontForContentSizeCategory = true
        view.backgroundColor = .clear
        view.textContainerInset = UIEdgeInsets(top: 7, left: 0, bottom: 7, right: 0)
        view.textContainer.lineFragmentPadding = 0
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.widthChanged = { [weak coordinator] view in coordinator?.measure(view) }
        return view
    }

    func updateUIView(_ view: Editor, context: Context) {
        let previous = context.coordinator.owner.theme
        context.coordinator.owner = self
        if previous != theme {
            view.font = theme.uiFont(16)
            context.coordinator.measure(view)
        }
        view.textColor = UIColor(theme.textPrimary)
        view.tintColor = UIColor(theme.accent)
        if view.markedTextRange == nil, view.text != text {
            view.text = text
            context.coordinator.measure(view)
        }
    }

    static func dismantleUIView(_ view: Editor, coordinator: Coordinator) {
        view.delegate = nil
        view.widthChanged = nil
    }

    @MainActor
    final class Coordinator: NSObject, UITextViewDelegate {
        var owner: MessageEditor
        private var nextHeight: CGFloat = 36

        init(_ owner: MessageEditor) { self.owner = owner }

        func textViewDidChange(_ textView: UITextView) {
            owner.composing = textView.markedTextRange != nil
            if !owner.composing { owner.text = textView.text ?? "" }
            measure(textView)
        }

        func measure(_ view: UITextView) {
            guard view.bounds.width > 0 else { return }
            let fitting = view.sizeThatFits(CGSize(width: view.bounds.width, height: .greatestFiniteMagnitude))
            let value = min(132, max(36, ceil(fitting.height)))
            view.showsVerticalScrollIndicator = fitting.height > 132
            guard value != nextHeight else { return }
            nextHeight = value
            DispatchQueue.main.async { [weak self] in
                guard let self, self.nextHeight == value else { return }
                self.owner.height = value
            }
        }
    }
}
