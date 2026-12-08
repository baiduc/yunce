import Photos
import PhotosUI
import SwiftUI

struct LibraryView: View {
    @Environment(AppModel.self) private var model
    @State private var showPicker = false
    @State private var showSettings = false
    @State private var showUploads = false
    @State private var showDenied = false

    var body: some View {
        VStack(spacing: 0) {
            if model.photos.isEmpty {
                header
                if model.libraryLimited {
                    Text("当前只能上传你允许访问的照片。实况图若选不到，请在系统设置里允许云册访问所有照片。")
                        .font(.footnote)
                        .foregroundStyle(Theme.muted)
                        .padding(.horizontal, 18)
                        .padding(.bottom, 10)
                }
            }
            content
        }
        .background(Theme.bg)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !model.uploads.isEmpty, model.photos.isEmpty { bottomBar }
        }
        .sheet(isPresented: $showPicker) {
            PhotoPicker(isPresented: $showPicker) { ids in
                model.enqueue(localIdentifiers: ids)
            } onRejected: {
                model.banner = "没有拿到相册权限，实况图没法按原文件上传。"
            }
            .ignoresSafeArea()
        }
        .sheet(isPresented: $showSettings) {
            SettingsView()
                .environment(model)
        }
        .sheet(isPresented: $showUploads) {
            UploadQueueView()
                .environment(model)
        }
        .alert("需要相册权限", isPresented: $showDenied) {
            Button("去设置") { openSettings() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("实况图要连同原始视频一起上传，需要读取相册里的原文件。")
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 4) {
                Text("云册")
                    .font(.system(size: 34, weight: .semibold, design: .serif))
                    .foregroundStyle(Theme.ink)
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(Theme.muted)
            }
            Spacer()
            HStack(spacing: 8) {
                Button(action: uploadTapped) {
                    Image(systemName: "plus")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(Theme.ink)
                        .frame(width: 40, height: 40)
                        .background(Theme.elevated, in: Circle())
                }
                .accessibilityLabel("上传照片")
                Button {
                    showSettings = true
                } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(Theme.ink)
                        .frame(width: 40, height: 40)
                        .background(Theme.elevated, in: Circle())
                }
                .accessibilityLabel("设置")
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 8)
        .padding(.bottom, 14)
    }

    private var subtitle: String {
        if model.total == 0 { return "把自己的照片放在这里" }
        return "\(model.total) 张 · \(model.liveCount) 张实况"
    }

    @ViewBuilder
    private var content: some View {
        if model.isLoading && model.photos.isEmpty {
            ProgressView("正在同步")
                .tint(Theme.live)
                .foregroundStyle(Theme.muted)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if model.photos.isEmpty {
            empty
        } else if let first = model.photos.first {
            PhotoDetailView(
                photo: first,
                embedded: true,
                onUpload: uploadTapped,
                onSettings: { showSettings = true },
                onUploads: { showUploads = true }
            )
        }
    }

    private var empty: some View {
        ScrollView {
            VStack(spacing: 14) {
                LiveMark(size: 54)
                    .padding(.top, 72)
                Text(emptyTitle)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(Theme.ink)
                Text(emptyMessage)
                    .font(.subheadline)
                    .foregroundStyle(Theme.muted)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 36)
                if let banner = model.banner {
                    Text(banner)
                        .font(.footnote)
                        .foregroundStyle(Theme.danger)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 28)
                    Button("重试") {
                        Task { await model.reload() }
                    }
                    .foregroundStyle(Theme.live)
                }
            }
            .frame(maxWidth: .infinity)
        }
        .refreshable { await model.reload() }
    }

    private var emptyTitle: String {
        switch model.filter {
        case .all: "相册还是空的"
        case .live: "还没有实况图"
        case .image: "还没有照片"
        case .video: "还没有视频"
        }
    }

    private var emptyMessage: String {
        switch model.filter {
        case .all: "从 iPhone 相册上传。实况图会保持可以按住播放。"
        case .live: "上传时选一张带实况标记的照片。"
        case .image, .video: "这个分类里还没有内容。"
        }
    }

    private var bottomBar: some View {
        Button {
            showUploads = true
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("上传任务")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.ink)
                    Text(uploadStatus)
                        .font(.caption)
                        .foregroundStyle(Theme.muted)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                if let speed = runningSpeed {
                    Text(speed)
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(Theme.live)
                }
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(Theme.muted)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(Theme.bg)
    }

    private var runningSpeed: String? {
        let running = model.uploads.filter { model.isRunning($0.id) }
        guard !running.isEmpty else { return nil }
        if running.count == 1 {
            let text = running[0].speedText
            return text.isEmpty || text == "—" ? nil : text
        }
        let rate = running.reduce(0) { $0 + $1.speedBytes }
        return rate > 1 ? YunCeFormat.speed(rate) : nil
    }

    private var uploadStatus: String {
        if model.runningCount > 1 {
            return "同时上传 \(model.runningCount) 项"
        }
        if let active = model.activeJob {
            return "\(active.title) · \(active.phase)"
        }
        let failed = model.uploads.filter { $0.error != nil }.count
        if model.waitingCount > 0 {
            return "\(model.waitingCount) 项等待上传"
        }
        if failed > 0 {
            return "\(failed) 项失败"
        }
        return "查看上传进度"
    }

    private func uploadTapped() {
        Task {
            if await model.ensureLibraryAccess() {
                showPicker = true
            } else {
                showDenied = true
            }
        }
    }

    private func openSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }
}

private struct PhotoPicker: UIViewControllerRepresentable {
    @Binding var isPresented: Bool
    var onPicked: ([String]) -> Void
    var onRejected: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var configuration = PHPickerConfiguration(photoLibrary: .shared())
        configuration.selectionLimit = 0
        configuration.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: PHPickerViewController, context: Context) {
        context.coordinator.parent = self
    }

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        var parent: PhotoPicker

        init(_ parent: PhotoPicker) {
            self.parent = parent
        }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            let ids = results.compactMap(\.assetIdentifier)
            if !results.isEmpty && ids.isEmpty {
                parent.onRejected()
            } else if !ids.isEmpty {
                parent.onPicked(ids)
            }
            parent.isPresented = false
        }
    }
}
