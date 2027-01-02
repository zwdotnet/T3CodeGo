import AVFoundation
import Combine
import T3ClientCore
import UIKit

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
    private(set) var presenter: UUID?
    @Published private(set) var loadingPhotos = 0
    @Published private(set) var uploading = false
    @Published private(set) var error: String?
    @Published private(set) var pending: [Source] = []
    private(set) var selection = UUID()
    private var operation: Task<Void, Never>?
    private var missingPhotos = 0
    private(set) var total = 0
    var blocked: Bool { loadingPhotos > 0 || uploading || !pending.isEmpty }

    func pick(_ choice: Picker, from presenter: UUID?) {
        guard !blocked, picker == nil else { return }
        if choice == .camera, [.denied, .restricted].contains(AVCaptureDevice.authorizationStatus(for: .video)) {
            error = "请在系统设置中允许访问相机。"
            return
        }
        selection = UUID()
        self.presenter = presenter
        error = nil
        picker = choice
    }

    func beginLoading(_ count: Int, selection token: UUID) {
        guard token == selection else { return }
        loadingPhotos = count
    }

    func reset() {
        selection = UUID()
        picker = nil
        presenter = nil
        operation?.cancel()
        operation = nil
        pending = []
        loadingPhotos = 0
        missingPhotos = 0
        total = 0
        error = nil
        uploading = false
    }

    func start(_ files: [Source], existing: [MessageDispatch.Attachment],
               upload: @escaping (Source, [MessageDispatch.Attachment]) async throws -> MessageDispatch.Attachment,
               received: @escaping (MessageDispatch.Attachment) -> Void) {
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
                    let item = try await upload(next, attached)
                    guard selection == token, !Task.isCancelled else { return }
                    received(item)
                    pending.removeFirst()
                    attached.append(item)
                }
                if missingPhotos > 0 { error = "有 \(missingPhotos) 张图片无法读取，请重新选择。" }
            } catch let failure {
                guard selection == token, !Task.isCancelled else { return }
                error = (failure as? T3Error)?.localizedDescription ?? "上传失败，请检查文件和连接。"
            }
        }
    }
}
