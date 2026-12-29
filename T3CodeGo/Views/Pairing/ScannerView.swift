import AVFoundation
import SwiftUI
import UIKit

struct ScannerView: View {
    enum Result { case scanned(String), unavailable, cancelled }
    let finish: (Result) -> Void

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            CameraPreview(finish: finish).ignoresSafeArea()
            VStack {
                HStack {
                    Button("取消") { finish(.cancelled) }
                        .padding(12).background(Color.black.opacity(0.6)).clipShape(Capsule())
                    Spacer()
                }
                Spacer()
                Image(systemName: "viewfinder").font(.system(size: 210, weight: .ultraLight))
                    .accessibilityHidden(true)
                Spacer()
                Text("将电脑上的配对二维码放入画面")
                    .padding(12).background(Color.black.opacity(0.6)).clipShape(Capsule())
            }
            .foregroundColor(.white)
            .padding()
        }
    }
}

private struct CameraPreview: UIViewControllerRepresentable {
    let finish: (ScannerView.Result) -> Void

    func makeUIViewController(context: Context) -> CameraController {
        let controller = CameraController()
        controller.finish = finish
        return controller
    }

    func updateUIViewController(_ controller: CameraController, context: Context) {}

    static func dismantleUIViewController(_ controller: CameraController, coordinator: ()) {
        controller.stop()
    }
}

/// 主线程在启动前完成一次配置。阻塞的启停操作只在专用串行队列执行。
private final class CameraStream: @unchecked Sendable {
    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "dev.t3codego.pair.camera")

    func setRunning(_ running: Bool) {
        queue.async { [self] in
            guard session.isRunning != running else { return }
            if running { session.startRunning() } else { session.stopRunning() }
        }
    }
}

private final class CameraController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var finish: ((ScannerView.Result) -> Void)?
    private let stream = CameraStream()
    private var session: AVCaptureSession { stream.session }
    private lazy var preview = AVCaptureVideoPreviewLayer(session: session)

    override func viewDidLoad() {
        super.viewDidLoad()
        preview.videoGravity = .resizeAspectFill
        view.layer.addSublayer(preview)
        Task { [weak self] in
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            guard let self, self.finish != nil else { return }
            if granted { self.configure() } else { self.complete(.unavailable) }
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        preview.frame = view.bounds
        guard let orientation = view.window?.windowScene?.interfaceOrientation,
              let connection = preview.connection else { return }
        if #available(iOS 17.0, *) {
            let angle: CGFloat
            switch orientation {
            case .portrait: angle = 90
            case .portraitUpsideDown: angle = 270
            case .landscapeLeft: angle = 180
            case .landscapeRight: angle = 0
            default: return
            }
            if connection.isVideoRotationAngleSupported(angle) { connection.videoRotationAngle = angle }
        } else if let rotation = AVCaptureVideoOrientation(rawValue: orientation.rawValue),
                  connection.isVideoOrientationSupported {
            connection.videoOrientation = rotation
        }
    }

    private func configure() {
        let metadata = AVCaptureMetadataOutput()
        guard let camera = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: camera), session.canAddInput(input) else {
            complete(.unavailable)
            return
        }
        session.addInput(input)
        guard session.canAddOutput(metadata) else { complete(.unavailable); return }
        session.addOutput(metadata)
        guard metadata.availableMetadataObjectTypes.contains(.qr) else { complete(.unavailable); return }
        metadata.metadataObjectTypes = [.qr]
        metadata.setMetadataObjectsDelegate(self, queue: .main)
        view.setNeedsLayout()
        stream.setRunning(true)
    }

    nonisolated func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject],
                                    from connection: AVCaptureConnection) {
        guard let code = objects.first as? AVMetadataMachineReadableCodeObject,
              let value = code.stringValue else { return }
        Task { @MainActor [weak self] in self?.complete(.scanned(value)) }
    }

    private func complete(_ result: ScannerView.Result) {
        guard let callback = finish else { return }
        stop()
        callback(result)
    }

    func stop() {
        finish = nil
        stream.setRunning(false)
    }
}
