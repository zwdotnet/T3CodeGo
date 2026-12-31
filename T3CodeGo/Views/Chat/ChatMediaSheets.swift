import AgentAppCore
import SwiftUI
import UIKit

// MARK: - Fullscreen Pinch-to-Zoom Image Viewer

struct PreviewImagePayload: Identifiable {
    let id = UUID()
    let image: UIImage
}

struct FullscreenImageViewer: View {
    let image: UIImage
    @Environment(\.presentationMode) private var presentationMode

    @State private var scale: CGFloat = 1.0
    @State private var lastScale: CGFloat = 1.0
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero
    @State private var showShareSheet: Bool = false

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.ignoresSafeArea()

            Image(uiImage: image)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .scaleEffect(scale)
                .offset(offset)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .gesture(
                    MagnificationGesture()
                        .onChanged { value in
                            let delta = value / lastScale
                            lastScale = value
                            scale = min(5.0, max(1.0, scale * delta))
                        }
                        .onEnded { _ in
                            lastScale = 1.0
                            if scale <= 1.02 {
                                withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                                    scale = 1.0
                                    offset = .zero
                                    lastOffset = .zero
                                }
                            }
                        }
                )
                .simultaneousGesture(
                    DragGesture()
                        .onChanged { value in
                            guard scale > 1.02 else { return }
                            offset = CGSize(
                                width: lastOffset.width + value.translation.width,
                                height: lastOffset.height + value.translation.height
                            )
                        }
                        .onEnded { value in
                            if scale <= 1.02 {
                                if value.translation.height > 120 {
                                    presentationMode.wrappedValue.dismiss()
                                }
                            } else {
                                lastOffset = offset
                            }
                        }
                )
                .onTapGesture(count: 2) {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                        if scale > 1.2 {
                            scale = 1.0
                            offset = .zero
                            lastOffset = .zero
                        } else {
                            scale = 2.6
                        }
                    }
                }

            HStack(spacing: 12) {
                Button {
                    Haptic.light()
                    showShareSheet = true
                } label: {
                    Image(systemName: "square.and.arrow.up")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(.white)
                        .frame(width: 36, height: 36)
                        .background(Circle().fill(Color.white.opacity(0.2)))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("保存或分享图片")

                Button {
                    presentationMode.wrappedValue.dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(.white)
                        .frame(width: 36, height: 36)
                        .background(Circle().fill(Color.white.opacity(0.2)))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭图片")
                .accessibilityIdentifier("chat.image.close")
            }
            .padding(.top, 18)
            .padding(.trailing, 18)
        }
        .sheet(isPresented: $showShareSheet) {
            ShareSheet(items: [image])
        }
    }
}

struct FreeTextSelectionPayload: Identifiable {
    let id = UUID()
    let text: String
    let title: String
}

struct SelectableTextSheet: View {
    let payload: FreeTextSelectionPayload
    let theme: AppTheme
    @Environment(\.presentationMode) private var presentationMode
    @State private var copiedAll: Bool = false

    var body: some View {
        NavigationView {
            ZStack {
                theme.background.ignoresSafeArea()
                FullScreenSelectableTextView(
                    text: payload.text,
                    font: theme.uiFont(16),
                    textColor: UIColor(theme.textPrimary),
                    lineSpacing: theme.lineSpacing(6.5),
                    tintColor: UIColor(theme.accent)
                )
            }
            .navigationTitle(payload.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button(copiedAll ? "已复制" : "复制全部") {
                        Haptic.light()
                        UIPasteboard.general.string = payload.text
                        copiedAll = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copiedAll = false }
                    }
                    .foregroundColor(copiedAll ? theme.onlineGreen : theme.accent)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        presentationMode.wrappedValue.dismiss()
                    }
                }
            }
        }
        .navigationViewStyle(.stack)
    }
}

private struct FullScreenSelectableTextView: UIViewRepresentable {
    let text: String
    let font: UIFont
    let textColor: UIColor
    let lineSpacing: CGFloat
    let tintColor: UIColor

    func makeUIView(context: Context) -> UITextView {
        let tv = UITextView()
        tv.backgroundColor = .clear
        tv.isEditable = false
        tv.isSelectable = true
        tv.isScrollEnabled = true
        tv.alwaysBounceVertical = true
        tv.tintColor = tintColor
        tv.textContainerInset = UIEdgeInsets(top: 16, left: 18, bottom: 28, right: 18)
        tv.attributedText = makeAttributed()
        return tv
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        uiView.tintColor = tintColor
        let next = makeAttributed()
        if !uiView.attributedText.isEqual(to: next) {
            uiView.attributedText = next
        }
    }

    private func makeAttributed() -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = lineSpacing
        style.lineBreakMode = .byWordWrapping
        return NSAttributedString(string: text, attributes: [
            .font: font,
            .foregroundColor: textColor,
            .paragraphStyle: style
        ])
    }
}
