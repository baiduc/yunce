import CoreLocation
import MapKit
import Observation
import SwiftUI
import UIKit

struct PhotoDetailView: View {
    var photo: CloudPhoto
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var currentID: String
    @State private var liveRemote: URL?
    @State private var liveFor: String?
    @State private var videoURL: URL?
    @State private var videoFor: String?
    @State private var progress: Double = 0
    @State private var imageProgress: Double?
    @State private var imageProgressFor: String?
    @State private var liveBuffer: Double?
    @State private var liveBufferFor: String?
    @State private var status = ""
    @State private var failure: String?
    @State private var notice: String?
    @State private var saving = false
    @State private var showInfo = false
    @State private var confirmDelete = false
    @State private var pull: CGFloat = 0
    @State private var zoom: CGFloat = 1
    @State private var zoomBase: CGFloat = 1
    @State private var pan: CGSize = .zero
    @State private var panOrigin: CGSize = .zero
    @State private var playbackAttempt = 0
    @State private var stills: [String: UIImage] = [:]
    @State private var decoding: [String: Task<UIImage?, Never>] = [:]
    @State private var bridge = PagerBridge()
    @State private var chromeVisible = true
    @State private var playback = VideoPlayback()

    init(photo: CloudPhoto) {
        self.photo = photo
        _currentID = State(initialValue: photo.id)
    }

    private var item: CloudPhoto {
        model.photoIndex(currentID).map { model.photos[$0] } ?? photo
    }

    private var zoomed: Bool { zoom > 1.04 }

    private var coverOpacity: Double {
        max(0.2, 1 - Double(pull) / 480)
    }

    var body: some View {
        let previous = neighbor(-1)
        let next = neighbor(1)
        GeometryReader { geo in
            let bleed = geo.safeAreaInsets
            let fullWidth = max(geo.size.width + bleed.leading + bleed.trailing, 1)
            let fullHeight = geo.size.height + bleed.top + bleed.bottom
            ZStack(alignment: .topLeading) {
                Theme.bg.opacity(coverOpacity)
                    .frame(width: fullWidth, height: fullHeight)
                    .offset(x: -bleed.leading, y: -bleed.top)
                PhotoStrip(
                    width: fullWidth,
                    height: fullHeight,
                    previous: previous,
                    next: next,
                    zoom: zoom,
                    pan: pan,
                    zoomed: zoomed,
                    pageToken: pageToken,
                    bridge: bridge,
                    image: { photo in
                        stills[photo.id] ?? model.thumbnails.images[photo.id]
                    },
                    onPull: setPull,
                    onDismiss: closeByPull,
                    onZoomPan: { dx, dy, ended in
                        zoomPan(dx: dx, dy: dy, ended: ended, width: fullWidth)
                    },
                    onCommit: commitPage,
                    onEdge: { direction in
                        if direction > 0 { Task { await model.loadMore() } }
                    }
                ) {
                    media()
                }
                .offset(x: -bleed.leading, y: -bleed.top + pull)
                VStack(spacing: 0) {
                    topBar
                    Spacer()
                    bottomBar
                }
                .frame(width: geo.size.width, height: geo.size.height)
                .offset(y: pull)
                .opacity(chromeVisible ? 1 : 0)
                .allowsHitTesting(chromeVisible)
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
            .contentShape(Rectangle())
            .modifier(StillInspect(
                enabled: item.kind == .image,
                onMotionBegan: beginMotion,
                onMotion: { dx, dy, vx, vy, ended in
                    bridge.moved(dx, dy, vx, vy, ended)
                },
                onPinchBegan: { zoomBase = max(zoom, 1) },
                onPinch: applyPinch,
                onPinchEnded: settleZoom
            ))
            .overlay {
                if showCenterPlay {
                    Button {
                        playback.play()
                    } label: {
                        Image(systemName: "play.fill")
                            .font(.system(size: 22, weight: .bold))
                            .foregroundStyle(Theme.ink)
                            .offset(x: 2)
                            .frame(width: 68, height: 68)
                            .background(Theme.bg.opacity(0.72), in: Circle())
                    }
                    .accessibilityLabel("播放")
                } else if showBuffering {
                    ProgressView()
                        .tint(Theme.ink)
                        .frame(width: 44, height: 44)
                        .background(Theme.bg.opacity(0.72), in: Circle())
                        .accessibilityLabel("正在缓冲")
                }
            }
        }
        .background(Theme.bg.opacity(coverOpacity).ignoresSafeArea())
        .background(UnclippedScreen())
        .presentationBackground(Theme.bg.opacity(coverOpacity))
        .task(id: currentID) { await load() }
        .task(id: currentID) { await model.loadThumb(currentID) }
        .task(id: previous?.id, priority: .utility) {
            if let previous { await preload(previous) }
        }
        .task(id: next?.id, priority: .utility) {
            if let next {
                await preload(next)
            } else if model.photoIndex(currentID) != nil {
                await model.loadMore(silently: true)
            }
        }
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

    private var previewImage: UIImage? {
        stills[item.id] ?? model.thumbnails.images[item.id]
    }

    private var pageToken: String {
        let full = stills[currentID] == nil ? "0" : "1"
        let thumb = model.thumbnails.images[currentID] == nil ? "0" : "1"
        let failed = failure == nil ? "0" : "1"
        return "\(currentID)|\(full)|\(thumb)|\(videoFor ?? "")|\(liveFor ?? "")|\(playbackAttempt)|\(zoomed)|\(failed)"
    }

    private var activeLiveURL: URL? {
        guard item.kind == .live, liveFor == item.id else { return nil }
        return liveRemote
    }

    private var activeVideoURL: URL? {
        guard item.kind == .video, videoFor == item.id else { return nil }
        return videoURL
    }

    @ViewBuilder
    private func media() -> some View {
        if let liveRemote = activeLiveURL {
            LiveStreamPlayer(
                url: liveRemote,
                cacheFile: MediaCache.file(id: item.id, name: MediaRole.video.filename(for: item)),
                still: previewImage,
                input: viewerInput(reserveBottom: false),
                onBuffer: { value in
                    guard liveBufferFor == currentID else { return }
                    liveBuffer = value >= 1 ? nil : value
                },
                onFailure: { message in
                    failure = message
                    status = ""
                }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let videoURL = activeVideoURL {
            StreamingVideoPlayer(
                url: videoURL,
                cacheFile: MediaCache.file(id: item.id, name: MediaRole.video.filename(for: item)),
                attempt: playbackAttempt,
                poster: model.thumbnails.images[item.id],
                input: viewerInput(reserveBottom: false),
                playback: playback,
                onFailure: { message in
                    failure = message
                    status = ""
                }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let image = previewImage {
            StillPhotoView(image: image, onSingleTap: toggleChrome, onDoubleTap: toggleZoom)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if failure == nil {
            ProgressView()
                .tint(Theme.ink)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func closeByPull() {
        withAnimation(.easeOut(duration: 0.18)) { pull = 720 }
        dismiss()
    }

    private func toggleChrome() {
        withAnimation(.easeOut(duration: 0.12)) {
            chromeVisible.toggle()
        }
    }

    private func viewerInput(reserveBottom: Bool) -> ViewerInput {
        ViewerInput(
            zoomed: zoomed,
            reserveBottom: reserveBottom,
            onTap: toggleChrome,
            onDoubleTap: toggleZoom,
            onMotionBegan: beginMotion,
            onMotion: { dx, dy, vx, vy, ended in
                bridge.moved(dx, dy, vx, vy, ended)
            },
            onPinchBegan: { zoomBase = max(zoom, 1) },
            onPinch: applyPinch,
            onPinchEnded: settleZoom
        )
    }

    private func beginMotion() {
        panOrigin = pan
        bridge.began()
    }

    private func setPull(_ value: CGFloat, animated: Bool) {
        if animated {
            withAnimation(.easeOut(duration: 0.22)) { pull = value }
        } else {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { pull = value }
        }
    }

    private func zoomPan(dx: CGFloat, dy: CGFloat, ended: Bool, width: CGFloat) {
        pan = clamped(CGSize(width: panOrigin.width + dx, height: panOrigin.height + dy), width: width)
        if ended { panOrigin = pan }
    }

    private func commitPage(_ next: CloudPhoto) {
        zoom = 1
        zoomBase = 1
        pan = .zero
        panOrigin = .zero
        pull = 0
        currentID = next.id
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
        guard let index = model.photoIndex(currentID) else { return nil }
        let next = index + direction
        guard model.photos.indices.contains(next) else { return nil }
        return model.photos[next]
    }

    private var topBar: some View {
        ZStack {
            viewerTitle
            HStack {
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
                } else {
                    Color.clear.frame(width: 36, height: 36)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
    }

    private var viewerTitle: some View {
        let parts = YunCeFormat.viewerDate(item.displayDate)
        return VStack(spacing: 0) {
            Text(parts.title)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Theme.ink)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Text(parts.time)
                .font(.system(size: 12))
                .foregroundStyle(Theme.muted)
                .monospacedDigit()
                .lineLimit(1)
        }
        .shadow(color: .black.opacity(0.22), radius: 2, y: 1)
        .padding(.horizontal, 88)
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
    }

    private var bottomBar: some View {
        VStack(spacing: 12) {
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
            } else if let caption = previewCaption {
                Text(caption)
                    .font(.footnote)
                    .foregroundStyle(Theme.muted)
                    .multilineTextAlignment(.center)
            }

            if item.kind == .video, activeVideoURL != nil, failure == nil, status.isEmpty {
                videoTransport
            }

            HStack(spacing: 0) {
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
                Spacer(minLength: 0)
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
                Spacer(minLength: 0)
                Button {
                    showInfo = true
                } label: {
                    Image(systemName: "info.circle")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Theme.ink)
                        .frame(width: 52, height: 52)
                        .background(Theme.elevated, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .accessibilityLabel("详情")
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 18)
        .padding(.bottom, 12)
        .background {
            LinearGradient(colors: [.clear, Theme.bg.opacity(0.92)], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea(edges: .bottom)
        }
    }

    private var showCenterPlay: Bool {
        item.kind == .video && activeVideoURL != nil && failure == nil && playback.started && !playback.playing
    }

    private var showBuffering: Bool {
        item.kind == .video && activeVideoURL != nil && failure == nil && playback.buffering
    }

    private var videoTransport: some View {
        let span = max(playback.duration, 0.01)
        return HStack(spacing: 10) {
            Button {
                playback.toggle()
            } label: {
                Image(systemName: playback.playing ? "pause.fill" : "play.fill")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(Theme.ink)
                    .offset(x: playback.playing ? 0 : 1)
                    .frame(width: 36, height: 36)
                    .background(Theme.elevated, in: Circle())
            }
            .accessibilityLabel(playback.playing ? "暂停" : "播放")
            Text(clock(playback.current))
                .font(.caption.weight(.medium).monospacedDigit())
                .foregroundStyle(Theme.muted)
                .frame(minWidth: 36, alignment: .trailing)
            Slider(
                value: Binding(
                    get: { min(max(playback.current, 0), span) },
                    set: { playback.scrub(to: $0) }
                ),
                in: 0...span,
                onEditingChanged: { editing in
                    if editing {
                        playback.beginScrub()
                    } else {
                        playback.endScrub()
                    }
                }
            )
            .disabled(playback.duration <= 0)
            .tint(Theme.ink)
            Text(clock(playback.duration))
                .font(.caption.weight(.medium).monospacedDigit())
                .foregroundStyle(Theme.muted)
                .frame(minWidth: 36, alignment: .leading)
        }
    }

    private func clock(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else { return "0:00" }
        let total = Int(seconds.rounded(.down))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%d:%02d", minutes, secs)
    }

    private var previewCaption: String? {
        guard item.kind == .image || item.kind == .live else { return nil }
        let originalShown = stills[item.id] != nil
        let thumbShown = !originalShown && model.thumbnails.images[item.id] != nil
        let liveLoading = item.kind == .live && liveBufferFor == item.id && liveBuffer != nil
        var parts: [String] = []
        if originalShown {
            parts.append("原图")
        } else if thumbShown {
            parts.append("缩略图")
        }
        if !originalShown, imageProgressFor == item.id, let imageProgress {
            parts.append("原图 \(Int((imageProgress * 100).rounded(.down)))%")
        }
        if liveLoading, let liveBuffer {
            parts.append("实况 \(Int((liveBuffer * 100).rounded(.down)))%")
        }
        let stillSettled = originalShown || (thumbShown && (imageProgressFor != item.id || imageProgress == nil))
        if item.kind == .live, !liveLoading, stillSettled {
            let source = originalShown ? "原图 · " : "缩略图 · "
            return source + "按住画面播放。保存到相册后，仍是实况图。"
        }
        if parts.isEmpty { return nil }
        return parts.joined(separator: " · ")
    }

    private func load() async {
        failure = nil
        notice = nil
        playback.reset()
        progress = 0
        status = ""
        imageProgress = nil
        liveBuffer = nil
        let subject = item
        switch subject.kind {
        case .video:
            playbackAttempt += 1
            liveRemote = nil
            liveFor = nil
            guard let url = model.videoPlaybackURL(subject) else {
                videoURL = nil
                videoFor = nil
                failure = "还没有连上电脑"
                return
            }
            videoURL = url
            videoFor = subject.id
            return
        case .live:
            videoURL = nil
            videoFor = nil
            guard let remote = model.videoPlaybackURL(subject) else {
                liveRemote = nil
                liveFor = nil
                failure = "还没有连上电脑"
                return
            }
            liveRemote = remote
            liveFor = subject.id
            liveBuffer = 0
            liveBufferFor = subject.id
        case .image:
            liveRemote = nil
            liveFor = nil
            videoURL = nil
            videoFor = nil
            liveBufferFor = nil
        }
        if stills[subject.id] != nil { return }
        imageProgress = 0
        imageProgressFor = subject.id
        do {
            try await loadStill(subject) { value in
                guard self.currentID == subject.id, self.imageProgressFor == subject.id else { return }
                self.imageProgress = value
            }
            if currentID == subject.id, imageProgressFor == subject.id {
                imageProgress = nil
            }
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, currentID == subject.id else { return }
            failure = error.localizedDescription
            status = ""
        }
    }

    private func preload(_ photo: CloudPhoto) async {
        async let thumbnail: Void = model.loadThumb(photo.id)
        // 快速翻页时只显示缩略图。已开始的下载可以由切到前台的同一资源接手。
        try? await Task.sleep(for: .milliseconds(180))
        if !Task.isCancelled, photo.hasImage, stills[photo.id] == nil {
            try? await loadStill(photo)
        }
        if !Task.isCancelled, photo.hasVideo,
           let remote = model.videoPlaybackURL(photo), !remote.isFileURL {
            let file = MediaCache.file(id: photo.id, name: MediaRole.video.filename(for: photo))
            _ = try? await VideoRanges.shared.block(remote: remote, file: file, at: 0, prefetch: true)
        }
        await thumbnail
    }

    private func loadStill(_ photo: CloudPhoto, progress: @escaping (Double) -> Void = { _ in }) async throws {
        let url = try await model.file(photo, role: .image, progress: progress)
        try Task.checkCancellation()
        let image = await decodedStill(at: url.path)
        try Task.checkCancellation()
        let visible = [currentID, neighbor(-1)?.id, neighbor(1)?.id].compactMap { $0 }
        guard let image, visible.contains(photo.id) else { return }
        stills = stills.filter { visible.contains($0.key) }
        stills[photo.id] = image
    }

    private func decodedStill(at path: String) async -> UIImage? {
        if let existing = decoding[path] { return await existing.value }
        let task = Task.detached(priority: Task.currentPriority) {
            ThumbnailStore.preview(URL(fileURLWithPath: path), limit: 3072) ?? UIImage(contentsOfFile: path)
        }
        decoding[path] = task
        defer { decoding[path] = nil }
        return await task.value
    }

    private func save() async {
        saving = true
        failure = nil
        defer { saving = false }
        do {
            let subject = item
            let result = try await model.saveToLibrary(subject) { value in
                progress = value
                status = "正在保存到相册"
            }
            status = ""
            if case .separate = result {
                notice = "设备未能合成实况图，已分别保存原图和视频"
            } else {
                notice = subject.kind == .live ? "已保存到相册，按住即可播放实况" : "已保存到相册"
            }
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
            try await model.delete(item)
            dismiss()
        } catch {
            failure = error.localizedDescription
        }
    }
}

private struct PhotoInfoSheet: View {
    var photo: CloudPhoto
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var coordinate: CLLocationCoordinate2D?
    @State private var place: String?
    @State private var regionName: String?

    var body: some View {
        NavigationStack {
            List {
                if let coordinate {
                    Map(initialPosition: .region(MKCoordinateRegion(
                        center: coordinate,
                        latitudinalMeters: 800,
                        longitudinalMeters: 800
                    ))) {
                        Marker("拍摄位置", coordinate: coordinate)
                    }
                    .mapStyle(.standard)
                    .frame(height: 220)
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .listRowInsets(EdgeInsets(top: 12, leading: 16, bottom: 4, trailing: 16))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("位置")
                            .font(.caption)
                            .foregroundStyle(Theme.muted)
                        Text(place ?? coordinateText(coordinate))
                            .foregroundStyle(Theme.ink)
                        if let regionName {
                            Text(regionName)
                                .font(.subheadline)
                                .foregroundStyle(Theme.muted)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .modifier(InfoRow())
                }
                info("类型", photo.kind.title)
                if photo.width > 0 && photo.height > 0 {
                    HStack(alignment: .top, spacing: 16) {
                        info("尺寸", "\(photo.width) × \(photo.height)", inline: true)
                        info("大小", photo.byteSize.fileSizeText, inline: true)
                    }
                    .modifier(InfoRow())
                } else {
                    info("大小", photo.byteSize.fileSizeText)
                }
                if let duration = photo.duration, duration > 0 {
                    info("时长", YunCeFormat.duration(duration))
                }
                info("时间", YunCeFormat.fullDate(photo.displayDate, weekday: true))
                if let devices = photo.devices {
                    let labels = devices.map { device in
                        model.uploadDevices?.first { $0.id == device.id }?.name ?? device.name
                    }
                    info("上传设备", labels.isEmpty ? UploadDevice.unknown.name : labels.joined(separator: "、"))
                }
                if let name = photo.imageFilename {
                    info("静图", name)
                }
                if let name = photo.videoFilename {
                    info(photo.kind == .live ? "实况视频" : "视频", name)
                }
            }
            .environment(\.defaultMinListRowHeight, 0)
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
        .task { await loadPlace() }
    }

    private func loadPlace() async {
        let spot: (latitude: Double, longitude: Double)?
        if let latitude = photo.latitude, let longitude = photo.longitude {
            spot = (latitude, longitude)
        } else {
            spot = await PhotoLocation.cached(for: photo)
        }
        guard let spot else { return }
        let next = CLLocationCoordinate2D(latitude: spot.latitude, longitude: spot.longitude)
        guard CLLocationCoordinate2DIsValid(next) else { return }
        coordinate = next
        let marks = try? await CLGeocoder().reverseGeocodeLocation(
            CLLocation(latitude: next.latitude, longitude: next.longitude)
        )
        guard let mark = marks?.first else { return }
        let lines = placeLines(mark)
        if !lines.title.isEmpty {
            place = lines.title
        }
        regionName = lines.subtitle
    }

    private func placeLines(_ mark: CLPlacemark) -> (title: String, subtitle: String?) {
        let title = mark.name ?? mark.thoroughfare ?? mark.locality ?? ""
        var parts: [String] = []
        for part in [mark.subLocality, mark.locality, mark.administrativeArea, mark.country] {
            guard let part, !part.isEmpty, part != title, !parts.contains(part) else { continue }
            parts.append(part)
        }
        return (title, parts.isEmpty ? nil : parts.joined(separator: " "))
    }

    private func coordinateText(_ coordinate: CLLocationCoordinate2D) -> String {
        let latitude = coordinate.latitude >= 0
            ? String(format: "北纬 %.5f", coordinate.latitude)
            : String(format: "南纬 %.5f", -coordinate.latitude)
        let longitude = coordinate.longitude >= 0
            ? String(format: "东经 %.5f", coordinate.longitude)
            : String(format: "西经 %.5f", -coordinate.longitude)
        return "\(latitude)，\(longitude)"
    }

    private func info(_ title: String, _ value: String, inline: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.caption)
                .foregroundStyle(Theme.muted)
            Text(value)
                .foregroundStyle(Theme.ink)
                .lineLimit(inline ? 1 : nil)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(InfoRow(enabled: !inline))
    }
}

private struct InfoRow: ViewModifier {
    var enabled = true

    func body(content: Content) -> some View {
        if enabled {
            content
                .listRowBackground(Theme.elevated)
                .listRowInsets(EdgeInsets(top: 7, leading: 16, bottom: 7, trailing: 16))
        } else {
            content
        }
    }
}

private final class PagerBridge {
    var began: () -> Void = {}
    var moved: (CGFloat, CGFloat, CGFloat, CGFloat, Bool) -> Void = { _, _, _, _, _ in }
}

private struct StripContext {
    var previous: CloudPhoto?
    var next: CloudPhoto?
    var zoomed: Bool
    var onPull: (CGFloat, Bool) -> Void
    var onDismiss: () -> Void
    var onZoomPan: (CGFloat, CGFloat, Bool) -> Void
    var onCommit: (CloudPhoto) -> Void
    var onEdge: (Int) -> Void
}

@MainActor
@Observable
private final class StripMotion {
    var slide: CGFloat = 0
    private var axis = 0
    private var origin: CGFloat = 0
    private var generation = 0

    func begin() {
        generation += 1
        axis = 0
        origin = slide
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { slide = origin }
    }

    func moved(dx: CGFloat, dy: CGFloat, vx: CGFloat, vy: CGFloat, ended: Bool, width: CGFloat, context: StripContext) {
        if context.zoomed {
            context.onZoomPan(dx, dy, ended)
            return
        }
        if !ended {
            if axis == 0, abs(dx) > 12 || abs(dy) > 12 {
                axis = abs(dx) > abs(dy) ? 1 : 2
            }
            if axis == 1 {
                context.onPull(0, false)
                track(resisted(origin + dx, context: context))
            } else if axis == 2, dy > 0 {
                track(0)
                context.onPull(dy, false)
            }
            return
        }
        let locked = axis
        axis = 0
        let raw = origin + dx
        if locked == 2 {
            if dy > 120, dy > abs(dx) {
                context.onDismiss()
                return
            }
            withAnimation(.easeOut(duration: 0.22)) { slide = 0 }
            context.onPull(0, true)
            return
        }
        if locked == 1 || abs(raw) > 0.5 {
            settle(raw: raw, vx: vx, vy: vy, width: width, context: context)
            return
        }
        withAnimation(.easeOut(duration: 0.22)) { slide = 0 }
        context.onPull(0, true)
    }

    private func resisted(_ raw: CGFloat, context: StripContext) -> CGFloat {
        if raw < 0, context.next == nil { return raw * 0.28 }
        if raw > 0, context.previous == nil { return raw * 0.28 }
        return raw
    }

    private func track(_ value: CGFloat) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { slide = value }
    }

    private func settle(raw: CGFloat, vx: CGFloat, vy: CGFloat, width: CGFloat, context: StripContext) {
        let flick = abs(vx) > 900 && abs(vx) > abs(vy)
        let far = abs(raw) > width * 0.22
        let direction = (flick ? vx : raw) < 0 ? 1 : -1
        let targetPhoto = (flick || far) ? (direction > 0 ? context.next : context.previous) : nil
        guard let targetPhoto else {
            if flick || far, direction > 0 { context.onEdge(direction) }
            withAnimation(.easeOut(duration: 0.22)) { slide = 0 }
            origin = 0
            return
        }
        generation += 1
        let token = generation
        let target = direction > 0 ? -width : width
        withAnimation(.easeOut(duration: 0.22), completionCriteria: .logicallyComplete) {
            slide = target
        } completion: {
            guard token == self.generation else { return }
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                self.slide = 0
                self.origin = 0
                context.onCommit(targetPhoto)
            }
        }
    }
}

private struct PhotoStrip<Page: View>: View {
    var width: CGFloat
    var height: CGFloat
    var previous: CloudPhoto?
    var next: CloudPhoto?
    var zoom: CGFloat
    var pan: CGSize
    var zoomed: Bool
    var pageToken: String
    var bridge: PagerBridge
    var image: (CloudPhoto) -> UIImage?
    var onPull: (CGFloat, Bool) -> Void
    var onDismiss: () -> Void
    var onZoomPan: (CGFloat, CGFloat, Bool) -> Void
    var onCommit: (CloudPhoto) -> Void
    var onEdge: (Int) -> Void
    @ViewBuilder var page: () -> Page
    @State private var motion = StripMotion()

    var body: some View {
        let pageWidth = max(width, 1)
        let _ = bind(pageWidth)
        strip(pageWidth: pageWidth)
    }

    private func bind(_ pageWidth: CGFloat) -> EmptyView {
        let context = StripContext(
            previous: previous,
            next: next,
            zoomed: zoomed,
            onPull: onPull,
            onDismiss: onDismiss,
            onZoomPan: onZoomPan,
            onCommit: onCommit,
            onEdge: onEdge
        )
        let motion = motion
        bridge.began = { motion.begin() }
        bridge.moved = { dx, dy, vx, vy, ended in
            motion.moved(dx: dx, dy: dy, vx: vx, vy: vy, ended: ended, width: pageWidth, context: context)
        }
        return EmptyView()
    }

    private func strip(pageWidth: CGFloat) -> some View {
        HStack(spacing: 0) {
            slot(previous, width: pageWidth)
            FrozenPage(token: pageToken, content: page())
                .equatable()
                .scaleEffect(zoom)
                .offset(x: pan.width, y: pan.height)
                .frame(width: pageWidth, height: height)
                .clipped()
            slot(next, width: pageWidth)
        }
        .frame(width: pageWidth * 3, height: height, alignment: .leading)
        .offset(x: motion.slide - pageWidth)
        .frame(width: pageWidth, height: height, alignment: .leading)
        .clipped()
    }

    private func slot(_ photo: CloudPhoto?, width: CGFloat) -> some View {
        Color.clear
            .frame(width: width, height: height)
            .overlay {
                if let photo, let uiImage = image(photo) {
                    Image(uiImage: uiImage)
                        .resizable()
                        .scaledToFit()
                }
            }
            .clipped()
    }
}

private struct FrozenPage<Content: View>: View, Equatable {
    var token: String
    var content: Content

    static func == (lhs: FrozenPage<Content>, rhs: FrozenPage<Content>) -> Bool {
        lhs.token == rhs.token
    }

    var body: some View { content }
}

private struct StillInspect: ViewModifier {
    var enabled: Bool
    var onMotionBegan: () -> Void
    var onMotion: (CGFloat, CGFloat, CGFloat, CGFloat, Bool) -> Void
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
                onMotion(value.translation.width, value.translation.height, value.velocity.width, value.velocity.height, false)
            }
            .onEnded { value in
                dragging = false
                onMotion(value.translation.width, value.translation.height, value.velocity.width, value.velocity.height, true)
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

private struct UnclippedScreen: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: .zero)
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        DispatchQueue.main.async {
            var ancestor = uiView.superview
            while let view = ancestor, view !== view.window {
                view.clipsToBounds = false
                ancestor = view.superview
            }
        }
    }
}
