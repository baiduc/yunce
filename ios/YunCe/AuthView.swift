import AVFoundation
import SwiftUI

struct ConnectView: View {
    @Environment(AppModel.self) private var model
    @State private var handling = false
    @State private var error: String?
    @State private var cameraDenied = false

    var body: some View {
        ZStack {
            if cameraDenied {
                Theme.bg.ignoresSafeArea()
            } else {
                QRScanner(isActive: !handling) { code in
                    guard !handling else { return }
                    handling = true
                    error = nil
                    Task {
                        error = await model.connect(code: code)
                        handling = false
                    }
                }
                .ignoresSafeArea()
            }

            VStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("云册")
                        .font(.system(size: 34, weight: .semibold, design: .serif))
                        .foregroundStyle(Theme.ink)
                    Text("扫描电脑浏览器里云册页面上的二维码。电脑有多个地址时，手机会逐个试，连上能用的那个。")
                        .font(.subheadline)
                        .foregroundStyle(Theme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(22)
                .background(Theme.bg.opacity(0.92))

                Spacer()

                VStack(alignment: .leading, spacing: 10) {
                    if cameraDenied {
                        Text("需要相机权限才能扫二维码。")
                            .font(.subheadline)
                            .foregroundStyle(Theme.ink)
                        Button("去设置打开相机") {
                            if let url = URL(string: UIApplication.openSettingsURLString) {
                                UIApplication.shared.open(url)
                            }
                        }
                        .foregroundStyle(Theme.live)
                    } else if let linking = model.linking {
                        ProgressView().tint(Theme.live)
                        Text("正在尝试")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Theme.live)
                        Text(linking)
                            .font(.subheadline)
                            .foregroundStyle(Theme.ink)
                            .textSelection(.enabled)
                    } else if let error {
                        Text(error)
                            .font(.subheadline)
                            .foregroundStyle(Theme.danger)
                            .fixedSize(horizontal: false, vertical: true)
                        Text("对准二维码再扫一次。")
                            .font(.footnote)
                            .foregroundStyle(Theme.muted)
                    } else {
                        Text("把二维码放进画面里")
                            .font(.subheadline)
                            .foregroundStyle(Theme.ink)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(22)
                .background(Theme.bg.opacity(0.94))
            }
        }
        .background(Theme.bg)
        .task { refreshCamera() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            refreshCamera()
        }
    }

    private func refreshCamera() {
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        cameraDenied = status == .denied || status == .restricted
    }
}

struct QRScanner: UIViewControllerRepresentable {
    var isActive: Bool
    var onCode: (String) -> Void

    func makeUIViewController(context: Context) -> ScannerController {
        let controller = ScannerController()
        controller.onCode = onCode
        return controller
    }

    func updateUIViewController(_ controller: ScannerController, context: Context) {
        controller.onCode = onCode
        controller.setActive(isActive)
    }
}

final class ScannerController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var onCode: ((String) -> Void)?
    private let session = AVCaptureSession()
    private var preview: AVCaptureVideoPreviewLayer?
    private var configured = false
    private var delivered = false
    private var wantsRunning = false
    private let queue = DispatchQueue(label: "yunce.qr")

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        preview?.frame = view.bounds
    }

    func setActive(_ active: Bool) {
        guard active != wantsRunning else { return }
        wantsRunning = active
        if active {
            delivered = false
            start()
        } else {
            stop()
        }
    }

    private func start() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            configureAndRun()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    if granted { self?.configureAndRun() }
                }
            }
        default:
            break
        }
    }

    private func configureAndRun() {
        if !configured {
            session.beginConfiguration()
            session.sessionPreset = .high
            guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
                    ?? AVCaptureDevice.default(for: .video),
                  let input = try? AVCaptureDeviceInput(device: device),
                  session.canAddInput(input)
            else {
                session.commitConfiguration()
                return
            }
            session.addInput(input)
            let output = AVCaptureMetadataOutput()
            guard session.canAddOutput(output) else {
                session.commitConfiguration()
                return
            }
            session.addOutput(output)
            output.setMetadataObjectsDelegate(self, queue: .main)
            output.metadataObjectTypes = [.qr]
            session.commitConfiguration()
            let layer = AVCaptureVideoPreviewLayer(session: session)
            layer.videoGravity = .resizeAspectFill
            layer.frame = view.bounds
            view.layer.insertSublayer(layer, at: 0)
            preview = layer
            configured = true
        }
        guard !session.isRunning else { return }
        queue.async { [weak self] in
            self?.session.startRunning()
        }
    }

    private func stop() {
        guard session.isRunning else { return }
        queue.async { [weak self] in
            self?.session.stopRunning()
        }
    }

    func metadataOutput(
        _ output: AVCaptureMetadataOutput,
        didOutput metadataObjects: [AVMetadataObject],
        from connection: AVCaptureConnection
    ) {
        guard !delivered,
              let code = metadataObjects.compactMap({ $0 as? AVMetadataMachineReadableCodeObject }).first?.stringValue,
              !code.isEmpty
        else { return }
        delivered = true
        onCode?(code)
    }

    deinit {
        if session.isRunning {
            session.stopRunning()
        }
    }
}
