import Photos
import SwiftUI
import UIKit

struct PhotoDetailView: View {
    var photo: CloudPhoto
    var embedded = false
    var onUpload: (() -> Void)?
    var onSettings: (() -> Void)?
    var onUploads: (() -> Void)?
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var currentID: String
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
    @State private var showsChrome = false
    @State private var pull: CGFloat = 0
    @State private var slide: CGFloat = 0
    @State private var zoom: CGFloat = 1
    @State private var zoomBase: CGFloat = 1
    @State private var pan: CGSize = .zero
    @State private var panOrigin: CGSize = .zero
    @State private var dragAxis = 0
    @State private var ignoreTap = false
    @State private var playbackAttempt = 0

    init(
        photo: CloudPhoto,
        embedded: Bool = false,
        onUpload: (() -> Void)? = nil,
        onSettings: (() -> Void)? = nil,
        onUploads: (() -> Void)? = nil
    ) {
        self.photo = photo
        self.embedded = embedded
        self.onUpload = onUpload
        self.onSettings = onSettings
        self.onUploads = onUploads
        _currentID = State(initialValue: photo.id)
    }

    private var item: CloudPhoto {
        model.photos.first { $0.id == currentID } ?? photo
    }

    private var zoomed: Bool { zoom > 1.04 }

    var body: some View {
        GeometryReader { geo in
            let width = max(geo.size.width, 1)
            ZStack {
                Theme.bg.opacity(max(0.2, 1 - Double(pull) / 480)).ignoresSafeArea()
                media(width: width)
                    .scaleEffect(zoom)
                    .offset(x: pan.width + slide, y: pan.height)
                    .frame(width: geo.size.width, height: geo.size.height)
                    .clipped()
                    .offset(y: pull)
                if showsChrome {
                    VStack(spacing: 0) {
                        topBar
                        Spacer()
                        bottomBar
                    }
                    .offset(y: pull)
                    .transition(.opacity)
                } else if failure == nil, !status.isEmpty {
                    VStack {
                        Spacer()
                        ProgressView(value: progress)
                            .tint(Theme.ink)
                            .padding(.horizontal, 32)
                            .padding(.bottom, 28)
                    }
                    .offset(y: pull)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .contentShape(Rectangle())
            .ignoresSafeArea()
            .modifier(StillInspect(
                enabled: item.kind != .video && live == nil,
                onMotionBegan: beginMotion,
                onMotion: { dx, dy, ended in
                    applyMotion(dx: dx, dy: dy, ended: ended, width: width)
                },
                onPinchBegan: { zoomBase = max(zoom, 1) },
                onPinch: applyPinch,
                onPinchEnded: settleZoom
            ))
        }
        .background(ClearPresentationBackground())
        .presentationBackground(.clear)
        .task(id: currentID) { await load() }
        .sheet(isPresented: $showInfo) {
            PhotoInfoSheet(photo: item)
        }
        .confirmationDialog("从云册删除这\(item.kind == .live ? "张实况图" : "个文件")？", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("删除", role: .destructive) {
                Task { await remove() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("手机相册里的原图不会受影响。")
        }
    }

    @ViewBuilder
    private func media(width: CGFloat) -> some View {
        if let live {
            LivePhotoPlayer(livePhoto: live, input: viewerInput(reserveBottom: false, width: width))
                .ignoresSafeArea()
        } else if let videoURL {
            StreamingVideoPlayer(
                url: videoURL,
                attempt: playbackAttempt,
                poster: model.thumbnails.images[item.id],
                input: viewerInput(reserveBottom: true, width: width),
                onFailure: { message in
                    failure = message
                    status = ""
                    withAnimation(.easeInOut(duration: 0.2)) { showsChrome = true }
                }
            )
            .ignoresSafeArea()
        } else if let still, item.kind == .image {
            StillPhotoView(image: still, onSingleTap: toggleChrome, onDoubleTap: toggleZoom)
        } else if let still {
            Image(uiImage: still)
                .resizable()
                .scaledToFit()
                .onTapGesture(perform: toggleChrome)
        } else if failure == nil {
            ProgressView()
                .tint(Theme.ink)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .onTapGesture(perform: toggleChrome)
        }
    }

    private func toggleChrome() {
        guard !ignoreTap, pull < 8 else { return }
        withAnimation(.easeInOut(duration: 0.2)) { showsChrome.toggle() }
    }

    private func closeByPull() {
        guard !embedded else {
            withAnimation(.spring(duration: 0.28)) { pull = 0 }
            return
        }
        withAnimation(.easeOut(duration: 0.18)) { pull = 720 }
        dismiss()
    }

    private func viewerInput(reserveBottom: Bool, width: CGFloat) -> ViewerInput {
        ViewerInput(
            zoomed: zoomed,
            reserveBottom: reserveBottom,
            onTap: toggleChrome,
            onDoubleTap: toggleZoom,
            onMotionBegan: beginMotion,
            onMotion: { dx, dy, ended in
                applyMotion(dx: dx, dy: dy, ended: ended, width: width)
            },
            onPinchBegan: { zoomBase = max(zoom, 1) },
            onPinch: applyPinch,
            onPinchEnded: settleZoom
        )
    }

    private func beginMotion() {
        panOrigin = pan
        dragAxis = 0
    }

    private func applyPinch(_ scale: CGFloat) {
        zoom = min(max(zoomBase * scale, 1), 5)
        if zoom <= 1 {
            pan = .zero
            panOrigin = .zero
        }
    }

    private func settleZoom() {
        zoomBase = zoom
        if zoom < 1.05 {
            withAnimation(.spring(duration: 0.25)) {
                zoom = 1
                zoomBase = 1
                pan = .zero
                panOrigin = .zero
            }
        }
    }

    private func toggleZoom() {
        ignoreTap = true
        withAnimation(.spring(duration: 0.25)) {
            if zoomed {
                zoom = 1
                zoomBase = 1
                pan = .zero
                panOrigin = .zero
            } else {
                zoom = 2.8
                zoomBase = 2.8
            }
        }
        Task {
            try? await Task.sleep(for: .milliseconds(280))
            ignoreTap = false
        }
    }

    private func applyMotion(dx: CGFloat, dy: CGFloat, ended: Bool, width: CGFloat) {
        if zoomed {
            let proposed = CGSize(width: panOrigin.width + dx, height: panOrigin.height + dy)
            pan = clamped(proposed, width: width)
            if ended {
                panOrigin = pan
                if hypot(dx, dy) > 8 {
                    ignoreTap = true
                    releaseTap()
                }
            }
            return
        }
        if !ended {
            if dragAxis == 0, abs(dx) > 12 || abs(dy) > 12 {
                dragAxis = abs(dx) > abs(dy) ? 1 : 2
                ignoreTap = true
            }
            if dragAxis == 1 {
                pull = 0
                let direction = dx < 0 ? 1 : -1
                slide = neighbor(direction) == nil ? dx * 0.28 : dx
            } else if dragAxis == 2, dy > 0 {
                slide = 0
                pull = dy
            }
            return
        }
        let axis = dragAxis
        dragAxis = 0
        if axis == 2, dy > 120, dy > abs(dx) {
            closeByPull()
            return
        }
        if axis == 1, abs(dx) > 64, abs(dx) > abs(dy) {
            turnPage(dx < 0 ? 1 : -1, width: width)
            releaseTap()
            return
        }
        withAnimation(.spring(duration: 0.28)) {
            pull = 0
            slide = 0
        }
        releaseTap()
    }

    private func releaseTap() {
        Task {
            try? await Task.sleep(for: .milliseconds(280))
            ignoreTap = false
        }
    }

    private func clamped(_ proposed: CGSize, width: CGFloat) -> CGSize {
        let limitX = max(0, (zoom - 1) * width / 2)
        let limitY = max(0, (zoom - 1) * width * 1.4 / 2)
        return CGSize(
            width: min(max(proposed.width, -limitX), limitX),
            height: min(max(proposed.height, -limitY), limitY)
        )
    }

    private func neighbor(_ direction: Int) -> CloudPhoto? {
        guard let index = model.photos.firstIndex(where: { $0.id == currentID }) else { return nil }
        let next = index + direction
        guard model.photos.indices.contains(next) else { return nil }
        return model.photos[next]
    }

    private func turnPage(_ direction: Int, width: CGFloat) {
        guard let next = neighbor(direction) else {
            if direction > 0 { Task { await model.loadMore() } }
            withAnimation(.spring(duration: 0.28)) { slide = 0; pull = 0 }
            return
        }
        let distance = max(width, 1)
        withAnimation(.easeOut(duration: 0.16)) {
            slide = direction > 0 ? -distance : distance
            pull = 0
        }
        Task {
            try? await Task.sleep(for: .milliseconds(150))
            slide = 0
            zoom = 1
            zoomBase = 1
            pan = .zero
            panOrigin = .zero
            currentID = next.id
        }
    }

    private var topBar: some View {
        HStack(spacing: 8) {
            if !embedded {
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(Theme.ink)
                        .frame(width: 36, height: 36)
                        .background(Theme.bg.opacity(0.72), in: Circle())
                }
                .accessibilityLabel("关闭")
            }
            Spacer()
            if item.kind == .live {
                HStack(spacing: 6) {
                    Image(systemName: "livephoto")
                    Text("实况")
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(Theme.ink)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Theme.bg.opacity(0.72), in: Capsule())
            }
            Spacer()
            if let onUpload {
                Button(action: onUpload) {
                    Image(systemName: "plus")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(Theme.ink)
                        .frame(width: 36, height: 36)
                        .background(Theme.bg.opacity(0.72), in: Circle())
                }
                .accessibilityLabel("上传照片")
            }
            if let onSettings {
                Button(action: onSettings) {
                    Image(systemName: "gearshape")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Theme.ink)
                        .frame(width: 36, height: 36)
                        .background(Theme.bg.opacity(0.72), in: Circle())
                }
                .accessibilityLabel("设置")
            }
            Button {
                showInfo = true
            } label: {
                Image(systemName: "info.circle")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(Theme.ink)
                    .frame(width: 36, height: 36)
                    .background(Theme.bg.opacity(0.72), in: Circle())
            }
            .accessibilityLabel("信息")
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
    }

    private var bottomBar: some View {
        VStack(spacing: 12) {
            if embedded, !model.uploads.isEmpty, let onUploads {
                Button(action: onUploads) {
                    HStack(spacing: 8) {
                        Text(model.runningCount > 0 ? "正在上传 \(model.runningCount) 项" : "上传任务")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Theme.ink)
                        Spacer(minLength: 8)
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(Theme.muted)
                    }
                }
                .buttonStyle(.plain)
            }
            if let notice {
                Text(notice)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Theme.ink)
            } else if let failure {
                Text(failure)
                    .font(.footnote)
                    .foregroundStyle(Theme.danger)
                    .multilineTextAlignment(.center)
                Button("重试") { Task { await load() } }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.ink)
            } else if !status.isEmpty {
                Text(status)
                    .font(.footnote)
                    .foregroundStyle(Theme.muted)
                ProgressView(value: progress)
                    .tint(Theme.live)
            } else if item.kind == .live {
                Text("按住画面播放。保存到相册后，仍是实况图。")
                    .font(.footnote)
                    .foregroundStyle(Theme.muted)
            }

            HStack(spacing: 12) {
                Spacer(minLength: 0)
                Button(action: { Task { await save() } }) {
                    Group {
                        if saving {
                            ProgressView().tint(Theme.ink)
                        } else {
                            Image(systemName: "square.and.arrow.down")
                                .font(.system(size: 16, weight: .semibold))
                        }
                    }
                    .foregroundStyle(Theme.ink)
                    .frame(width: 52, height: 52)
                    .background(Theme.elevated, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .disabled(saving)
                .accessibilityLabel("保存到相册")

                Button {
                    confirmDelete = true
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Theme.ink)
                        .frame(width: 52, height: 52)
                        .background(Theme.elevated, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .accessibilityLabel("删除")
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 18)
        .padding(.bottom, 12)
        .background(
            LinearGradient(colors: [.clear, Theme.bg.opacity(0.92)], startPoint: .top, endPoint: .bottom)
        )
    }

    private func load() async {
        failure = nil
        notice = nil
        let subject = item
        still = nil
        live = nil
        videoURL = nil
        progress = 0
        if subject.kind == .video {
            playbackAttempt += 1
        }
        do {
            switch subject.kind {
            case .image:
                status = "正在取回照片"
                let url = try await model.file(subject, role: .image) { progress = $0 }
                guard currentID == subject.id else { return }
                still = UIImage(contentsOfFile: url.path)
            case .video:
                guard let url = model.remoteURL(subject, role: .video) else {
                    failure = "还没有连上电脑"
                    showsChrome = true
                    return
                }
                model.loadThumb(subject.id)
                guard currentID == subject.id else { return }
                videoURL = url
                status = ""
            case .live:
                status = "正在取回静图"
                let imageURL = try await model.file(subject, role: .image) { progress = $0 * 0.5 }
                guard currentID == subject.id else { return }
                still = UIImage(contentsOfFile: imageURL.path)
                status = "正在取回实况视频"
                let movieURL = try await model.file(subject, role: .video) { progress = 0.5 + $0 * 0.5 }
                guard currentID == subject.id else { return }
                status = "正在合成实况"
                live = try await LivePhotoLoader.load(imageURL: imageURL, videoURL: movieURL, placeholder: still)
                guard currentID == subject.id else { return }
            }
            status = ""
        } catch is CancellationError {
            return
        } catch {
            failure = error.localizedDescription
            status = ""
            showsChrome = true
        }
    }

    private func save() async {
        saving = true
        failure = nil
        defer { saving = false }
        do {
            let subject = item
            try await model.saveToLibrary(subject) { value in
                progress = value
                status = "正在保存到相册"
            }
            status = ""
            notice = subject.kind == .live ? "已保存到相册，按住即可播放实况" : "已保存到相册"
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        } catch is CancellationError {
            return
        } catch {
            status = ""
            failure = error.localizedDescription
            showsChrome = true
        }
    }

    private func remove() async {
        do {
            try await model.delete(item)
            if embedded {
                if let next = model.photos.first {
                    currentID = next.id
                }
            } else {
                dismiss()
            }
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

private struct StillInspect: ViewModifier {
    var enabled: Bool
    var onMotionBegan: () -> Void
    var onMotion: (CGFloat, CGFloat, Bool) -> Void
    var onPinchBegan: () -> Void
    var onPinch: (CGFloat) -> Void
    var onPinchEnded: () -> Void
    @State private var dragging = false
    @State private var pinching = false

    func body(content: Content) -> some View {
        if enabled {
            content
                .simultaneousGesture(drag)
                .simultaneousGesture(pinch)
        } else {
            content
        }
    }

    private var drag: some Gesture {
        DragGesture(minimumDistance: 14, coordinateSpace: .global)
            .onChanged { value in
                if !dragging {
                    dragging = true
                    onMotionBegan()
                }
                onMotion(value.translation.width, value.translation.height, false)
            }
            .onEnded { value in
                dragging = false
                onMotion(value.translation.width, value.translation.height, true)
            }
    }

    private var pinch: some Gesture {
        MagnificationGesture()
            .onChanged { value in
                if !pinching {
                    pinching = true
                    onPinchBegan()
                }
                onPinch(value)
            }
            .onEnded { _ in
                pinching = false
                onPinchEnded()
            }
    }
}

private struct ClearPresentationBackground: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: .zero)
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        DispatchQueue.main.async {
            uiView.superview?.superview?.backgroundColor = .clear
        }
    }
}
