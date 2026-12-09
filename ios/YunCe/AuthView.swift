import AVFoundation
import SwiftUI

struct ConnectView: View {
    @Environment(AppModel.self) private var model
    @FocusState private var addressFocused: Bool
    @State private var address = ""
    @State private var scanning = false
    @State private var scannedCode: String?
    @State private var error: String?
    @State private var cameraDenied = false

    private var canConnect: Bool {
        !address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Spacer(minLength: 0)
            VStack(alignment: .leading, spacing: 12) {
                Text("云册")
                    .font(.system(size: 34, weight: .semibold, design: .serif))
                    .foregroundStyle(Theme.ink)
                Text("可以扫电脑浏览器里云册页面上的二维码，也可以输入页面上列出的地址。电脑有多个地址时，手机会逐个试，连上能用的那个。")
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
        .fullScreenCover(isPresented: $scanning, onDismiss: {
            guard let code = scannedCode else { return }
            scannedCode = nil
            Task { error = await model.connect(code: code) }
        }) {
            ScanCover(
                onCode: { code in
                    scannedCode = code
                    error = nil
                    scanning = false
                },
                onClose: {
                    scannedCode = nil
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
            if let linking = model.linking {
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
                TextField("电脑地址", text: $address, prompt: Text("192.168.1.8:8787"))
                    .focused($addressFocused)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .textContentType(.URL)
                    .submitLabel(.go)
                    .onSubmit(submitAddress)
                    .modifier(YunCeField())
                Button("连接") {
                    submitAddress()
                }
                .buttonStyle(LiveButtonStyle(enabled: canConnect))
                .disabled(!canConnect)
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
                } else {
                    Button(error == nil ? "扫码" : "重新扫码") {
                        startScan()
                    }
                    .buttonStyle(LiveButtonStyle())
                }
            }
        }
    }

    private func submitAddress() {
        let text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, model.linking == nil else { return }
        addressFocused = false
        Task { error = await model.connect(code: text) }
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
                    Button {
                        locked = true
                        onClose()
                    } label: {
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
    private let sessionQueue = DispatchQueue(label: "yunce.qr.session")
    private let metadataQueue = DispatchQueue(label: "yunce.qr.metadata")
    private var output: AVCaptureMetadataOutput?
    private var preview: AVCaptureVideoPreviewLayer?
    private var configured = false
    private var appeared = false
    private var wantsRunning = false
    private var armed = false
    private var delivered = false
    private var pending: String?
    private var acceptWork: DispatchWorkItem?

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        markAppeared()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        appeared = false
        sync()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        preview?.frame = view.bounds
        if view.window != nil {
            markAppeared()
        }
    }

    func setActive(_ active: Bool) {
        guard active != wantsRunning else { return }
        wantsRunning = active
        sync()
    }

    private func markAppeared() {
        guard !appeared else { return }
        appeared = true
        sync()
    }

    private func sync() {
        let shouldRun = wantsRunning && appeared
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if shouldRun {
                if !self.armed {
                    self.pending = nil
                    self.acceptWork?.cancel()
                    self.acceptWork = nil
                }
                self.configureAndStart()
            } else {
                self.stopOnQueue()
            }
        }
    }

    private func configureAndStart() {
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else { return }
        if !configured {
            guard setupSession() else { return }
        }
        guard let output else { return }
        enableQR(output)
        let ready = output.metadataObjectTypes.contains(.qr)
        if !session.isRunning {
            session.startRunning()
        }
        // 冷启动时，提交配置之前写上的类型会被丢掉，会话要再启动一次才认二维码。
        if !ready {
            enableQR(output)
            if session.isRunning, output.metadataObjectTypes.contains(.qr) {
                session.stopRunning()
                session.startRunning()
            }
        }
        armed = session.isRunning
    }

    private func setupSession() -> Bool {
        session.beginConfiguration()
        if session.canSetSessionPreset(.high) {
            session.sessionPreset = .high
        }
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
                ?? AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input)
        else {
            session.commitConfiguration()
            return false
        }
        session.addInput(input)
        let output = AVCaptureMetadataOutput()
        guard session.canAddOutput(output) else {
            session.commitConfiguration()
            return false
        }
        session.addOutput(output)
        output.setMetadataObjectsDelegate(self, queue: metadataQueue)
        self.output = output
        session.commitConfiguration()
        configured = true
        DispatchQueue.main.async { [weak self] in
            self?.installPreview()
        }
        return true
    }

    private func enableQR(_ output: AVCaptureMetadataOutput) {
        guard output.availableMetadataObjectTypes.contains(.qr),
              !output.metadataObjectTypes.contains(.qr)
        else { return }
        session.beginConfiguration()
        output.metadataObjectTypes = [.qr]
        session.commitConfiguration()
    }

    private func installPreview() {
        guard preview == nil else { return }
        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = .resizeAspectFill
        layer.frame = view.bounds
        view.layer.insertSublayer(layer, at: 0)
        preview = layer
    }

    private func stopOnQueue() {
        armed = false
        pending = nil
        acceptWork?.cancel()
        acceptWork = nil
        guard session.isRunning else { return }
        session.stopRunning()
    }

    func metadataOutput(
        _ output: AVCaptureMetadataOutput,
        didOutput metadataObjects: [AVMetadataObject],
        from connection: AVCaptureConnection
    ) {
        guard let code = metadataObjects.compactMap({ $0 as? AVMetadataMachineReadableCodeObject }).first?.stringValue,
              !code.isEmpty
        else { return }
        sessionQueue.async { [weak self] in
            self?.note(code)
        }
    }

    // 屏幕上的二维码第一帧经常解错。同一段内容再出现一次，或停稳一小会儿，才收下。
    private func note(_ code: String) {
        guard armed, !delivered, !ServerURL.candidates(from: code).isEmpty else { return }
        if code == pending {
            accept(code)
            return
        }
        pending = code
        acceptWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.armed, self.pending == code, !self.delivered else { return }
            self.accept(code)
        }
        acceptWork = work
        sessionQueue.asyncAfter(deadline: .now() + .milliseconds(400), execute: work)
    }

    private func accept(_ code: String) {
        guard armed, !delivered else { return }
        delivered = true
        pending = nil
        acceptWork?.cancel()
        acceptWork = nil
        DispatchQueue.main.async { [weak self] in
            self?.onCode?(code)
        }
    }

    deinit {
        let output = output
        let session = session
        metadataQueue.sync {
            output?.setMetadataObjectsDelegate(nil, queue: nil)
        }
        sessionQueue.async {
            if session.isRunning {
                session.stopRunning()
            }
        }
    }
}
