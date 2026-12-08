import Photos
import SwiftUI
import UIKit

struct PhotoDetailView: View {
    var photo: CloudPhoto
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var still: UIImage?
    @State private var live: PHLivePhoto?
    @State private var videoURL: URL?
    @State private var progress: Double = 0
    @State private var status = ""
    @State private var failure: String?
    @State private var notice: String?
    @State private var saving = false
    @State private var showInfo = false
    @State private var confirmDelete = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            media
            VStack {
                topBar
                Spacer()
                bottomBar
            }
        }
        .task { await load() }
        .sheet(isPresented: $showInfo) {
            PhotoInfoSheet(photo: photo)
        }
        .confirmationDialog("从云册删除这\(photo.kind == .live ? "张实况图" : "个文件")？", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("删除", role: .destructive) {
                Task { await remove() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("手机相册里的原图不会受影响。")
        }
    }

    @ViewBuilder
    private var media: some View {
        if let live {
            LivePhotoPlayer(livePhoto: live)
                .ignoresSafeArea()
        } else if let videoURL {
            LocalVideoPlayer(url: videoURL)
                .ignoresSafeArea()
        } else if let still, photo.kind == .image {
            StillPhotoView(image: still)
                .padding(.horizontal, 0)
        } else if let still {
            Image(uiImage: still)
                .resizable()
                .scaledToFit()
        } else if failure == nil {
            ProgressView()
                .tint(.white)
        }
    }

    private var topBar: some View {
        HStack {
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .background(.black.opacity(0.45), in: Circle())
            }
            .accessibilityLabel("关闭")
            Spacer()
            if photo.kind == .live {
                HStack(spacing: 6) {
                    Image(systemName: "livephoto")
                    Text("实况")
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.black.opacity(0.45), in: Capsule())
            }
            Spacer()
            Button {
                showInfo = true
            } label: {
                Image(systemName: "info.circle")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .background(.black.opacity(0.45), in: Circle())
            }
            .accessibilityLabel("信息")
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
    }

    private var bottomBar: some View {
        VStack(spacing: 12) {
            if let notice {
                Text(notice)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white)
            } else if let failure {
                Text(failure)
                    .font(.footnote)
                    .foregroundStyle(Theme.danger)
                    .multilineTextAlignment(.center)
                Button("重试") { Task { await load() } }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
            } else if !status.isEmpty {
                Text(status)
                    .font(.footnote)
                    .foregroundStyle(.white.opacity(0.8))
                ProgressView(value: progress)
                    .tint(Theme.live)
            } else if photo.kind == .live {
                Text("按住画面播放。保存到相册后，仍是实况图。")
                    .font(.footnote)
                    .foregroundStyle(.white.opacity(0.78))
            }

            HStack(spacing: 12) {
                Button(action: { Task { await save() } }) {
                    if saving {
                        ProgressView().tint(Theme.onLive)
                    } else {
                        Text("保存到相册")
                    }
                }
                .buttonStyle(LiveButtonStyle(enabled: !saving))
                .disabled(saving)

                Button {
                    confirmDelete = true
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 52, height: 52)
                        .background(.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .accessibilityLabel("删除")
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 18)
        .padding(.bottom, 12)
        .background(
            LinearGradient(colors: [.clear, .black.opacity(0.72)], startPoint: .top, endPoint: .bottom)
        )
    }

    private func load() async {
        failure = nil
        notice = nil
        do {
            switch photo.kind {
            case .image:
                status = "正在取回照片"
                let url = try await model.file(photo, role: .image) { progress = $0 }
                still = UIImage(contentsOfFile: url.path)
            case .video:
                status = "正在取回视频"
                videoURL = try await model.file(photo, role: .video) { progress = $0 }
            case .live:
                status = "正在取回静图"
                let imageURL = try await model.file(photo, role: .image) { progress = $0 * 0.5 }
                still = UIImage(contentsOfFile: imageURL.path)
                status = "正在取回实况视频"
                let movieURL = try await model.file(photo, role: .video) { progress = 0.5 + $0 * 0.5 }
                status = "正在合成实况"
                live = try await LivePhotoLoader.load(imageURL: imageURL, videoURL: movieURL, placeholder: still)
            }
            status = ""
        } catch is CancellationError {
            return
        } catch {
            failure = error.localizedDescription
            status = ""
        }
    }

    private func save() async {
        saving = true
        failure = nil
        defer { saving = false }
        do {
            try await model.saveToLibrary(photo) { value in
                progress = value
                status = "正在保存到相册"
            }
            status = ""
            notice = photo.kind == .live ? "已保存到相册，按住即可播放实况" : "已保存到相册"
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        } catch is CancellationError {
            return
        } catch {
            status = ""
            failure = error.localizedDescription
        }
    }

    private func remove() async {
        do {
            try await model.delete(photo)
            dismiss()
        } catch {
            failure = error.localizedDescription
        }
    }
}

private struct PhotoInfoSheet: View {
    var photo: CloudPhoto
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                info("类型", photo.kind.title)
                if photo.width > 0 && photo.height > 0 {
                    info("尺寸", "\(photo.width) × \(photo.height)")
                }
                if let duration = photo.duration, duration > 0 {
                    info("时长", YunCeFormat.duration(duration))
                }
                info("时间", YunCeFormat.fullDate(photo.displayDate))
                info("大小", photo.byteSize.fileSizeText)
                if let name = photo.imageFilename {
                    info("静图", name)
                }
                if let name = photo.videoFilename {
                    info(photo.kind == .live ? "实况视频" : "视频", name)
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.bg)
            .navigationTitle("信息")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .preferredColorScheme(.dark)
        .presentationDetents([.medium, .large])
    }

    private func info(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption)
                .foregroundStyle(Theme.muted)
            Text(value)
                .foregroundStyle(Theme.ink)
        }
        .listRowBackground(Theme.elevated)
    }
}
