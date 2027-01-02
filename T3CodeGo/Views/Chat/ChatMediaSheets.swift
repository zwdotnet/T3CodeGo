import AgentAppCore
import SwiftUI
import UIKit
import T3ClientCore

// MARK: - 图片浏览

struct GalleryImage {
    let reference: String
    let cacheScope: String
    let cacheKey: String
    let load: () async throws -> Data

    init(reference: String, cacheScope: String, connection: UUID, load: @escaping () async throws -> Data) {
        self.reference = reference
        self.cacheScope = cacheScope
        self.cacheKey = DiskImageCache.cacheKey(for: cacheScope + "|" + reference, namespace: connection)
        self.load = load
    }

    static func attachment(id: String, name: String, mimeType: String?, workspace: WorkspaceStore,
                           scope: DeliveryScope) -> GalleryImage {
        GalleryImage(reference: "attachment:" + id, cacheScope: scope.attachmentCacheScope, connection: scope.connectionId) {
            try await workspace.imageData(source: .attachment(id), name: name, mimeType: mimeType, in: scope)
        }
    }
}

struct PreviewImagePayload: Identifiable {
    let id = UUID()
    let pages: [GalleryImage]
    let index: Int
    let image: UIImage

    init?(pages: [GalleryImage], index: Int, image: UIImage) {
        guard pages.indices.contains(index) else { return nil }
        // 与 T3 手机版一样，按资源去重，打开时固定图片顺序和选中页。
        let key = pages[index].cacheKey
        var keys = Set<String>()
        let distinct = pages.filter { keys.insert($0.cacheKey).inserted }
        guard let selected = distinct.firstIndex(where: { $0.cacheKey == key }) else { return nil }
        self.pages = distinct
        self.index = selected
        self.image = image
    }
}

struct FullscreenImageViewer: View {
    private let pages: [GalleryImage]
    @Environment(\.dismiss) private var dismiss
    @State private var index: Int
    @State private var images: [Int: UIImage]
    @State private var failed = false
    @State private var reload = 0
    @State private var scale: CGFloat = 1
    @State private var lastScale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero
    @State private var drag: CGSize = .zero
    @State private var axis: Axis?
    @State private var showShareSheet = false

    init(payload: PreviewImagePayload) {
        pages = payload.pages
        _index = State(initialValue: payload.index)
        _images = State(initialValue: [payload.index: payload.image])
    }

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                Color.black.ignoresSafeArea()
                let neighbors = max(0, index - 1)..<min(pages.count, index + 2)
                ForEach(neighbors, id: \.self) { page in
                    pageView(page)
                        .frame(width: proxy.size.width, height: proxy.size.height)
                        .scaleEffect(page == index ? scale : 1)
                        .offset(page == index ? offset : .zero)
                        .offset(x: CGFloat(page - index) * (proxy.size.width + 16) + drag.width, y: drag.height)
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .contentShape(Rectangle())
            .gesture(pan(in: proxy.size))
            .simultaneousGesture(zoom)
            .onTapGesture(count: 2) {
                withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                    scale = scale > 1.2 ? 1 : 2.6
                    offset = .zero
                    lastOffset = .zero
                }
            }
            .overlay(alignment: .topTrailing) { controls }
            .overlay(alignment: .bottom) {
                if pages.count > 1 {
                    Text("\(index + 1) / \(pages.count)")
                        .font(.subheadline.monospacedDigit()).foregroundColor(.white)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(Capsule().fill(Color.black.opacity(0.48)))
                        .padding(.bottom, 16).accessibilityIdentifier("chat.image.position")
                }
            }
        }
        .background(Color.black.ignoresSafeArea())
        .task(id: "\(index)-\(reload)") { await loadPage(index) }
        .sheet(isPresented: $showShareSheet) {
            if let image = images[index] { ShareSheet(items: [image]) }
        }
    }

    @ViewBuilder
    private func pageView(_ page: Int) -> some View {
        if let image = images[page] {
            Image(uiImage: image).resizable().aspectRatio(contentMode: .fit)
                .accessibilityLabel("第 \(page + 1) 张图片")
                .accessibilityIdentifier("chat.image.page.\(page)")
        } else if page == index && failed {
            Button { reload += 1 } label: { Label("重新加载图片", systemImage: "arrow.clockwise") }
                .foregroundColor(.white)
        } else if page == index {
            ProgressView().tint(.white)
        } else if let thumbnail = DiskImageCache.shared.cachedImage(forKey: pages[page].cacheKey, maxPixelSize: 320) ??
                    DiskImageCache.shared.cachedImage(forKey: pages[page].cacheKey, maxPixelSize: 960) {
            Image(uiImage: thumbnail).resizable().aspectRatio(contentMode: .fit)
        }
    }

    @MainActor
    private func loadPage(_ page: Int) async {
        failed = false
        images = images.filter { abs($0.key - page) <= 1 }
        guard images[page] == nil else { return }
        let item = pages[page]
        let key = item.cacheKey
        if let hit = await DiskImageCache.shared.loadImage(forKey: key) {
            if !Task.isCancelled, page == index { images[page] = hit }
            return
        }
        do {
            let data = try await item.load()
            try Task.checkCancellation()
            guard let image = UIImage(data: data) else { failed = true; return }
            DiskImageCache.shared.storeData(data, forKey: key)
            images[page] = image
        } catch {
            if !Task.isCancelled, page == index { failed = true }
        }
    }

    // 原图大小时整屏接收翻页和下拉。放大后拖动只平移图片。
    private func pan(in size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 8)
            .onChanged { value in
                let delta = value.translation
                if scale > 1.02 {
                    let x = size.width * (scale - 1) / 2
                    let y = size.height * (scale - 1) / 2
                    offset = CGSize(width: min(x, max(-x, lastOffset.width + delta.width)),
                                    height: min(y, max(-y, lastOffset.height + delta.height)))
                    return
                }
                if axis == nil { axis = abs(delta.width) > abs(delta.height) ? .horizontal : .vertical }
                if axis == .vertical {
                    drag.height = max(0, delta.height)
                } else {
                    let atEdge = delta.width > 0 ? index == 0 : index == pages.count - 1
                    drag.width = atEdge ? delta.width * 0.2 : delta.width
                }
            }
            .onEnded { value in
                defer { axis = nil }
                if scale > 1.02 {
                    lastOffset = offset
                    drag = .zero
                    return
                }
                let predicted = value.predictedEndTranslation
                if axis == .vertical, drag.height > 90 || (drag.height > 24 && predicted.height > 180) {
                    dismiss()
                    return
                }
                withAnimation(.easeOut(duration: 0.22)) {
                    if axis == .horizontal, abs(drag.width) > size.width * 0.22 || abs(predicted.width) > size.width * 0.45 {
                        let next = index + (drag.width < 0 ? 1 : -1)
                        if pages.indices.contains(next) { index = next }
                    }
                    drag = .zero
                }
            }
    }

    private var zoom: some Gesture {
        MagnificationGesture()
            .onChanged { value in
                scale = min(5, max(1, scale * value / lastScale))
                lastScale = value
                axis = nil
                drag = .zero
            }
            .onEnded { _ in
                lastScale = 1
                if scale <= 1.02 {
                    withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                        scale = 1
                        offset = .zero
                        lastOffset = .zero
                    }
                }
            }
    }

    private var controls: some View {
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
            .disabled(images[index] == nil)
            .accessibilityLabel("保存或分享图片")

            Button {
                dismiss()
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
