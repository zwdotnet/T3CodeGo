import AgentAppCore
import AVFoundation
import QuickLook
import SwiftUI
import T3ClientCore
import UniformTypeIdentifiers

extension DeliveryScope {
    // 每次配对分配新的连接 UUID。签票 URL 永远不参与缓存键。
    var attachmentCacheScope: String { connectionId.uuidString + "/" + environmentId }
    var chatLinkContext: LinkContext {
        LinkContext(baseURL: nil, sessionId: threadId.rawValue,
                    cacheScope: attachmentCacheScope + "/" + threadId.rawValue)
    }
}

struct ImageAccessButton: View {
    let theme: AppTheme
    let pair: () -> Void

    var body: some View {
        Button(action: pair) {
            Label("重新配对以读取电脑图片", systemImage: "lock")
                .font(.subheadline).frame(maxWidth: .infinity, minHeight: 56)
                .background(RoundedRectangle(cornerRadius: 14).fill(theme.surfaceElevated))
        }
        .buttonStyle(.plain)
    }
}

@MainActor
struct MessageImageThumbnail: View {
    let workspace: WorkspaceStore
    let scope: DeliveryScope
    let id: String
    let name: String
    let mimeType: String?
    let theme: AppTheme
    let onPreview: (UIImage) -> Void

    var body: some View {
        AuthenticatedRemoteImageView(
            urlString: "attachment:" + id, theme: theme, cacheScope: scope.attachmentCacheScope,
            loadData: { target in
                try await workspace.imageData(target, name: name, mimeType: mimeType, in: scope)
            }, onPreview: onPreview
        )
        .accessibilityLabel("预览" + name)
        .accessibilityIdentifier("chat.thumbnail." + id)
    }
}

/// 每个编辑器各持有自己的任务。票据和临时文件不进入草稿，失败后保留当前选取供重试。
@MainActor
final class AttachmentTransferStore: ObservableObject {
    enum Picker: String, Identifiable {
        case camera, photos, file
        var id: String { rawValue }
    }
    enum Source {
        case image(UIImage)
        case file(URL)
    }
    @Published var picker: Picker?
    @Published private(set) var loadingPhotos = 0
    @Published private(set) var uploading = false
    @Published private(set) var error: String?
    @Published private(set) var pending: [Source] = []
    private(set) var selection = UUID()
    private var operation: Task<Void, Never>?
    private var missingPhotos = 0
    private(set) var total = 0
    var blocked: Bool { loadingPhotos > 0 || uploading || !pending.isEmpty }

    func pick(_ choice: Picker) {
        guard !blocked else { return }
        if choice == .camera, [.denied, .restricted].contains(AVCaptureDevice.authorizationStatus(for: .video)) {
            error = "请在系统设置中允许访问相机。"
            return
        }
        selection = UUID()
        error = nil
        picker = choice
    }

    func beginLoading(_ count: Int, selection token: UUID) {
        guard token == selection else { return }
        loadingPhotos = count
    }

    func reset() {
        selection = UUID()
        operation?.cancel()
        operation = nil
        pending = []
        loadingPhotos = 0
        missingPhotos = 0
        total = 0
        error = nil
        uploading = false
    }

    func start(_ files: [Source], workspace: WorkspaceStore, scope: DeliveryScope, question: Bool,
               existing: [MessageDispatch.Attachment], received: @escaping (MessageDispatch.Attachment) -> Void) {
        guard !uploading else { return }
        if pending.isEmpty {
            missingPhotos = max(0, loadingPhotos - files.count)
            total = files.count
        }
        loadingPhotos = 0
        pending = files
        error = nil
        uploading = true
        let token = selection
        operation = Task { [weak self] in
            guard let self else { return }
            defer {
                if selection == token {
                    uploading = false
                    operation = nil
                }
            }
            // 沿用 HermesGo 的顺序上传。每张成功后立即写入原草稿，重试从失败项继续。
            var attached = existing
            do {
                while let next = pending.first {
                    try Task.checkCancellation()
                    let item = try await upload(next, workspace: workspace, scope: scope, question: question, existing: attached)
                    guard selection == token, !Task.isCancelled else { return }
                    pending.removeFirst()
                    attached.append(item)
                    received(item)
                }
                if missingPhotos > 0 { error = "有 \(missingPhotos) 张图片无法读取，请重新选择。" }
            } catch let failure {
                guard selection == token, !Task.isCancelled else { return }
                error = (failure as? T3Error)?.localizedDescription ?? "上传失败，请检查文件和连接。"
            }
        }
    }

    private func upload(_ content: Source, workspace: WorkspaceStore, scope: DeliveryScope, question: Bool,
                        existing: [MessageDispatch.Attachment]) async throws -> MessageDispatch.Attachment {
        var temporary: URL?
        defer { if let temporary { try? FileManager.default.removeItem(at: temporary) } }
        let file: URL
        let info: AttachmentUpload
        switch content {
        case .image(let image):
            guard let bytes = await ImagePreparer.prepareJPEGData(from: image, compress: true) else {
                throw T3Error.attachmentUnsupported
            }
            try Task.checkCancellation()
            file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".jpg")
            temporary = file
            try bytes.write(to: file, options: [.atomic, .completeFileProtection])
            info = AttachmentUpload(type: .image, name: "照片-\(UUID().uuidString.prefix(6)).jpg",
                                    mimeType: "image/jpeg", sizeBytes: UInt64(bytes.count))
        case .file(let url):
            file = url
            let fields = try url.resourceValues(forKeys: [.fileSizeKey, .contentTypeKey, .isRegularFileKey])
            guard fields.isRegularFile == true, let size = fields.fileSize, size > 0 else {
                throw T3Error.attachmentUnsupported
            }
            let mime = fields.contentType?.preferredMIMEType ?? "application/octet-stream"
            let image = UploadLimits.imageTypes.contains(mime) && size <= Int(UploadLimits.imageBytes)
            info = AttachmentUpload(type: image ? .image : .file, name: url.lastPathComponent,
                                    mimeType: mime, sizeBytes: UInt64(size))
        }
        try Task.checkCancellation()
        guard let limits = workspace.access?.uploads, !question || limits.questions else { throw T3Error.operateDenied }
        try limits.validate(info, with: existing)
        let reference = try await workspace.upload(file, info: info, in: scope, question: question)
        try Task.checkCancellation()
        if reference.type == .image {
            let key = DiskImageCache.cacheKey(for: scope.attachmentCacheScope + "|attachment:" + reference.id)
            // 草稿发布后缩略图会立即读缓存。在后台完成写入，再释放临时文件、交付附件。
            await Task.detached(priority: .userInitiated) {
                guard let data = try? Data(contentsOf: file, options: .mappedIfSafe) else { return }
                let cache = DiskImageCache.shared
                cache.storeDataSync(data, key: key)
                if let thumbnail = DiskImageCache.downsample(data: data, maxPixelSize: 320) {
                    cache.storeInMemory(thumbnail, forKey: key, maxPixelSize: 320)
                }
            }.value
            try Task.checkCancellation()
        }
        return reference
    }
}

@MainActor
struct AttachmentActions: View {
    @ObservedObject var transfer: AttachmentTransferStore
    let limits: UploadLimits

    var body: some View {
        if limits.images {
            if UIImagePickerController.isSourceTypeAvailable(.camera) {
                Button { transfer.pick(.camera) } label: { Label("拍照", systemImage: "camera") }
            }
            Button { transfer.pick(.photos) } label: { Label("选择图片", systemImage: "photo.on.rectangle") }
                .accessibilityIdentifier("composer.photos")
        }
        if limits.files != nil {
            Button { transfer.pick(.file) } label: { Label("选择文件", systemImage: "doc") }
        }
    }
}

@MainActor
struct AttachmentTray: View {
    @ObservedObject var transfer: AttachmentTransferStore
    let workspace: WorkspaceStore
    let scope: DeliveryScope
    let files: [MessageDispatch.Attachment]
    let question: Bool
    let append: (MessageDispatch.Attachment) -> Void
    let remove: (String) -> Void
    @State private var visible = false
    @State private var previewImage: PreviewImagePayload?
    @Environment(\.colorScheme) private var colorScheme
    private var theme: AppTheme { AppTheme(isDark: colorScheme == .dark) }

    var body: some View {
        VStack(spacing: 6) {
            if !files.isEmpty || !transfer.pending.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(files) { item in
                            if item.type == .image || item.mimeType.hasPrefix("image/") {
                                ZStack(alignment: .topTrailing) {
                                    MessageImageThumbnail(workspace: workspace, scope: scope, id: item.id,
                                                          name: item.name, mimeType: item.mimeType, theme: theme) {
                                        openGallery(image: $0, selected: item.id)
                                    }
                                    .scaleEffect(2.0 / 3.0).frame(width: 64, height: 64)
                                    Button { remove(item.id) } label: {
                                        Image(systemName: "xmark.circle.fill").symbolRenderingMode(.palette)
                                            .foregroundStyle(.white, .black.opacity(0.58)).frame(width: 26, height: 26)
                                    }.accessibilityLabel("移除" + item.name)
                                }
                            } else {
                                HStack(spacing: 2) {
                                    AttachmentLink(workspace: workspace, scope: scope, id: item.id,
                                                   name: item.name, mimeType: item.mimeType)
                                    Button { remove(item.id) } label: {
                                        Image(systemName: "xmark.circle.fill").foregroundColor(.secondary)
                                            .frame(width: 32, height: 40)
                                    }.accessibilityLabel("移除" + item.name)
                                }
                                .padding(.leading, 9).background(RoundedRectangle(cornerRadius: 12).fill(Color.secondary.opacity(0.1)))
                            }
                        }
                        ForEach(Array(transfer.pending.enumerated()), id: \.offset) { index, source in
                            if case .image(let image) = source {
                                Image(uiImage: image).resizable().aspectRatio(contentMode: .fill)
                                    .frame(width: 64, height: 64)
                                    .overlay(Color.black.opacity(0.45))
                                    .overlay(Group {
                                        if index == 0 {
                                            if transfer.uploading { ProgressView().tint(.white) }
                                            else { Button(action: retry) { Image(systemName: "arrow.clockwise") }.foregroundColor(.white) }
                                        }
                                    })
                                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            }
                        }
                    }
                }
            }
            if transfer.blocked || transfer.error != nil {
                HStack {
                    if transfer.loadingPhotos > 0 {
                        ProgressView().scaleEffect(0.7)
                        Text("正在读取 \(transfer.loadingPhotos) 张图片…")
                    } else if transfer.uploading {
                        ProgressView().scaleEffect(0.7)
                        let current = min(transfer.total, transfer.total - transfer.pending.count + 1)
                        Text(transfer.total > 1 ? "正在上传 \(current) / \(transfer.total)" : "正在上传…")
                    } else if let error = transfer.error {
                        Text(error).foregroundColor(.orange)
                        if !transfer.pending.isEmpty { Button("重试", action: retry) }
                    }
                    Spacer(minLength: 2)
                    if transfer.error != nil && transfer.pending.count > 1 {
                        Button("跳过") { upload(Array(transfer.pending.dropFirst())) }
                    }
                    Button(transfer.error == nil ? "取消" : "移除", action: transfer.reset)
                }
                .font(.footnote).frame(minHeight: 38)
            }
        }
        .buttonStyle(.borderless)
        .fullScreenCover(item: $previewImage) { FullscreenImageViewer(payload: $0) }
        .onAppear { visible = true }
        .onDisappear {
            visible = false
            if previewImage == nil { transfer.reset() }
        }
        .sheet(item: $transfer.picker) { choice in
            let token = transfer.selection
            switch choice {
            case .camera: CameraPicker { photo in upload([.image(photo)]) }
            case .photos:
                MultiPhotoPicker(maxSelection: min(4, UploadLimits.attachmentCount - files.count), onLoading: { count in
                    transfer.beginLoading(count, selection: token)
                }) { images in
                    guard transfer.selection == token else { return }
                    upload(images.map(AttachmentTransferStore.Source.image))
                }
            case .file: DocumentPicker { url in upload([.file(url)]) }
            }
        }
    }

    private func openGallery(image: UIImage, selected: String) {
        guard visible else { return }
        let photos = files.filter { $0.type == .image || $0.mimeType.hasPrefix("image/") }
        guard let index = photos.firstIndex(where: { $0.id == selected }) else { return }
        let pages = photos.map {
            GalleryImage.attachment(id: $0.id, name: $0.name, mimeType: $0.mimeType, workspace: workspace, scope: scope)
        }
        previewImage = PreviewImagePayload(pages: pages, index: index, image: image)
    }

    private func retry() { upload(transfer.pending) }

    private func upload(_ sources: [AttachmentTransferStore.Source]) {
        guard visible else { return }
        transfer.start(sources, workspace: workspace, scope: scope, question: question, existing: files, received: append)
    }
}

private struct CameraPicker: UIViewControllerRepresentable {
    @Environment(\.dismiss) private var dismiss
    let receive: (UIImage) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ picker: UIImagePickerController, context: Context) {}

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let parent: CameraPicker
        init(_ parent: CameraPicker) { self.parent = parent }
        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { parent.dismiss() }
        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            parent.dismiss()
            if let image = info[.originalImage] as? UIImage { parent.receive(image) }
        }
    }
}

private struct DocumentPicker: UIViewControllerRepresentable {
    @Environment(\.dismiss) private var dismiss
    let receive: (URL) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.data], asCopy: true)
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ picker: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let parent: DocumentPicker
        init(_ parent: DocumentPicker) { self.parent = parent }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { parent.dismiss() }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            parent.dismiss()
            if let file = urls.first { parent.receive(file) }
        }
    }
}

@MainActor
struct AttachmentLink: View {
    let workspace: WorkspaceStore
    let scope: DeliveryScope
    let id: String
    let name: String
    let mimeType: String?
    @State private var task: Task<Void, Never>?
    @State private var preview: LocalPreview?
    @State private var issue: String?

    @Environment(\.colorScheme) private var scheme
    private var iconName: String {
        let ext = (name as NSString).pathExtension.lowercased()
        switch ext {
        case "ppt", "pptx", "key": return "rectangle.on.rectangle.angled"
        case "pdf": return "doc.richtext.fill"
        case "doc", "docx", "pages": return "doc.text.fill"
        case "xls", "xlsx", "csv", "numbers": return "tablecells.fill"
        case "zip", "tar", "gz", "7z", "rar": return "doc.zipper"
        case "mp3", "wav", "m4a", "aac", "ogg", "flac": return "waveform"
        case "mp4", "mov", "mkv", "webm", "avi": return "film.fill"
        default: return "doc.fill"
        }
    }

    var body: some View {
        let theme = AppTheme(isDark: scheme == .dark)
        Button { download() } label: {
            HStack(spacing: 8) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous).fill(theme.accentSoft)
                    if task != nil { ProgressView().scaleEffect(0.7) }
                    else { Image(systemName: iconName).font(.system(size: 15, weight: .semibold)).foregroundColor(theme.accent) }
                }
                .frame(width: 34, height: 34)
                Text(name).font(.system(size: 12.5, weight: .medium)).foregroundColor(theme.textPrimary)
                    .lineLimit(2).truncationMode(.middle).frame(maxWidth: 136, alignment: .leading)
            }
            .padding(.horizontal, 10).padding(.vertical, 8)
            .frame(minHeight: 54, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(theme.surfaceElevated))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(theme.border, lineWidth: 0.7))
        }
        .accessibilityLabel("打开或保存" + name)
        .disabled(task != nil)
        .contextMenu {
            Button { download(saveOnly: true) } label: { Label("存储到文件", systemImage: "folder.badge.plus") }
        }
        .onDisappear { task?.cancel() }
        .sheet(item: $preview) { file in
            DownloadedFileSheet(file: file)
        }
        .alert("无法打开附件", isPresented: Binding(get: { issue != nil }, set: { if !$0 { issue = nil } })) {
            Button("好") { issue = nil }
        } message: { Text(issue ?? "") }
    }

    private func download(saveOnly: Bool = false) {
        guard task == nil else { return }
        task = Task {
            defer { task = nil }
            do {
                let file = try await workspace.download(id: id, name: name, mimeType: mimeType, in: scope)
                defer { try? FileManager.default.removeItem(at: file) }
                try Task.checkCancellation()
                preview = try LocalPreview(file: file, name: name, mimeType: mimeType, saveOnly: saveOnly)
            } catch {
                if !Task.isCancelled { issue = (error as? T3Error)?.localizedDescription ?? "请检查连接后再试。" }
            }
        }
    }
}

final class LocalPreview: Identifiable {
    let url: URL
    let saveOnly: Bool
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    init(file: URL, name: String, mimeType: String? = nil, saveOnly: Bool = false) throws {
        var leaf = (name.replacingOccurrences(of: "\\", with: "/") as NSString).lastPathComponent
        guard !leaf.isEmpty, leaf != ".", leaf != "..", !leaf.contains("/") else { throw T3Error.invalidResponse }
        if (leaf as NSString).pathExtension.isEmpty, let mimeType,
           let ext = UTType(mimeType: mimeType)?.preferredFilenameExtension {
            leaf += "." + ext
        }
        let suffix = (leaf as NSString).pathExtension
        if leaf.utf8.count > 255 {
            let ext = suffix.isEmpty || suffix.utf8.count > 32 ? "" : "." + suffix
            var stem = leaf.dropLast(ext.count)
            while stem.utf8.count + ext.utf8.count > 255 { stem = stem.dropLast() }
            leaf = String(stem) + ext
        }
        self.saveOnly = saveOnly
        url = directory.appendingPathComponent(leaf)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        do {
            try FileManager.default.moveItem(at: file, to: url)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }
    deinit { try? FileManager.default.removeItem(at: directory) }
}

/// 大文件保留在临时目录，Quick Look 和文件选择器共用同一个本地 URL。
struct DownloadedFileSheet: View {
    let file: LocalPreview
    @Environment(\.dismiss) private var dismiss
    @State private var exporting = false

    private var canPreview: Bool {
        let archives = ["zip", "tar", "gz", "7z", "rar", "ipa", "dmg"]
        return !file.saveOnly && !archives.contains(file.url.pathExtension.lowercased()) &&
            QLPreviewController.canPreview(file.url as NSURL)
    }

    var body: some View {
        if canPreview {
            NavigationView {
                FilePreview(file: file.url)
                    .navigationTitle(file.url.lastPathComponent)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("存储") { exporting = true }
                                .accessibilityLabel("存储到文件").accessibilityIdentifier("chat.file.save")
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("完成") { dismiss() }.accessibilityIdentifier("chat.file.close")
                        }
                    }
            }
            .navigationViewStyle(.stack)
            .sheet(isPresented: $exporting) { FileExportPicker(file: file) }
        } else {
            FileExportPicker(file: file)
        }
    }
}

private struct FileExportPicker: UIViewControllerRepresentable {
    let file: LocalPreview
    @Environment(\.dismiss) private var dismiss

    func makeCoordinator() -> Coordinator { Coordinator(file: file, dismiss: dismiss) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let controller = UIDocumentPickerViewController(forExporting: [file.url], asCopy: true)
        controller.delegate = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        // 选择器完成拷贝前保留源文件，即使原消息行已滚出复用区。
        let file: LocalPreview
        let dismiss: DismissAction
        init(file: LocalPreview, dismiss: DismissAction) {
            self.file = file
            self.dismiss = dismiss
        }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { dismiss() }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { dismiss() }
    }
}

private struct FilePreview: UIViewControllerRepresentable {
    let file: URL
    func makeCoordinator() -> Coordinator { Coordinator(file) }
    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }
    func updateUIViewController(_ controller: QLPreviewController, context: Context) {}
    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        let url: URL
        init(_ url: URL) { self.url = url }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem { url as NSURL }
    }
}
