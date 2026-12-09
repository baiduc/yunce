import AVFoundation
import SwiftUI

struct ConnectView: View {
    @Environment(AppModel.self) private var model
    @State private var scanning = false
    @State private var error: String?
    @State private var cameraDenied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Spacer(minLength: 0)
            VStack(alignment: .leading, spacing: 12) {
                Text("云册")
                    .font(.system(size: 34, weight: .semibold, design: .serif))
                    .foregroundStyle(Theme.ink)
                Text("扫描电脑浏览器里云册页面上的二维码。电脑有多个地址时，手机会逐个试，连上能用的那个。")
                    .font(.subheadline)
                    .foregroundStyle(Theme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 28)
            Spacer(minLength: 0)
            homeActions
                .padding(.horizontal, 22)
                .padding(.bottom, 28)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.bg)
        .fullScreenCover(isPresented: $scanning) {
            ScanCover(
                onCode: { code in
                    scanning = false
                    error = nil
                    Task { error = await model.connect(code: code) }
                },
                onClose: {
                    scanning = false
                    error = nil
                }
            )
        }
        .task { refreshCamera() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            refreshCamera()
        }
    }

    private var homeActions: some View {
        VStack(alignment: .leading, spacing: 14) {
            if cameraDenied {
                Text("需要相机权限才能扫二维码。")
                    .font(.subheadline)
                    .foregroundStyle(Theme.ink)
                Button("去设置打开相机") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
                .buttonStyle(LiveButtonStyle())
            } else if let linking = model.linking {
                ProgressView().tint(Theme.live)
                Text("正在尝试")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.live)
                Text(linking)
                    .font(.subheadline)
                    .foregroundStyle(Theme.ink)
                    .textSelection(.enabled)
            } else {
                if let error {
                    Text(error)
                        .font(.subheadline)
                        .foregroundStyle(Theme.danger)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Button(error == nil ? "扫码" : "重新扫码") {
                    startScan()
                }
                .buttonStyle(LiveButtonStyle())
            }
        }
    }

    private func startScan() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            scanning = true
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { granted in
                DispatchQueue.main.async {
                    if granted {
                        scanning = true
                    } else {
                        cameraDenied = true
                    }
                }
            }
        default:
            cameraDenied = true
        }
    }

    private func refreshCamera() {
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        cameraDenied = status == .denied || status == .restricted
    }
}

private struct ScanCover: View {
    var onCode: (String) -> Void
    var onClose: () -> Void
    @State private var locked = false

    var body: some View {
        ZStack {
            QRScanner(isActive: !locked) { code in
                guard !locked else { return }
                locked = true
                onCode(code)
            }
            .ignoresSafeArea()

            VStack(spacing: 0) {
                HStack {
                    Button(action: onClose) {
                        Image(systemName: "xmark")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(Theme.ink)
                            .frame(width: 36, height: 36)
                            .background(Theme.bg.opacity(0.72), in: Circle())
                    }
                    .accessibilityLabel("关闭")
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                Spacer()
                Text("把二维码放进画面里")
                    .font(.subheadline)
                    .foregroundStyle(Theme.ink)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(22)
                    .background(Theme.bg.opacity(0.94))
            }
        }
        .background(Color.black)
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
