import Photos
import SwiftUI

struct LibraryView: View {
    @Environment(AppModel.self) private var model
    @State private var opened: CloudPhoto?
    @State private var showPicker = false
    @State private var showSettings = false
    @State private var showUploads = false
    @State private var showDenied = false
    @State private var pendingDelete: CloudPhoto?

    private let columns = [GridItem(.adaptive(minimum: 108), spacing: 2)]

    var body: some View {
        VStack(spacing: 0) {
            header
            filters
            if model.libraryLimited {
                Text("当前只能上传你允许访问的照片。实况图若选不到，请在系统设置里允许云册访问所有照片。")
                    .font(.footnote)
                    .foregroundStyle(Theme.muted)
                    .padding(.horizontal, 18)
                    .padding(.bottom, 10)
            }
            content
        }
        .background(Theme.bg)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !model.uploads.isEmpty { bottomBar }
        }
        .fullScreenCover(isPresented: $showPicker) {
            DeviceLibraryView(
                onCancel: { showPicker = false },
                onUpload: { ids in
                    showPicker = false
                    guard !ids.isEmpty else { return }
                    let queued = ids
                    Task { @MainActor in
                        model.enqueue(localIdentifiers: queued)
                    }
                }
            )
        }
        .sheet(isPresented: $showSettings) {
            SettingsView()
                .environment(model)
        }
        .sheet(isPresented: $showUploads) {
            UploadQueueView()
                .environment(model)
        }
        .fullScreenCover(item: $opened) { photo in
            PhotoDetailView(photo: photo)
                .environment(model)
        }
        .alert("需要相册权限", isPresented: $showDenied) {
            Button("去设置") { openSettings() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("实况图要连同原始视频一起上传，需要读取相册里的原文件。")
        }
        .confirmationDialog(
            "从云册删除？",
            isPresented: Binding(
                get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("删除", role: .destructive) {
                if let photo = pendingDelete {
                    Task { await remove(photo) }
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("只从云册删除，手机相册里的原图还在。")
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

    private var filters: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(LibraryFilter.allCases) { filter in
                    Button {
                        Task { await model.setFilter(filter) }
                    } label: {
                        HStack(spacing: 5) {
                            if filter == .live {
                                Image(systemName: "livephoto")
                            }
                            Text(filter.title)
                        }
                        .font(.subheadline.weight(.medium))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .foregroundStyle(model.filter == filter ? Theme.onLive : Theme.ink)
                        .background(chipColor(filter), in: Capsule())
                        .overlay {
                            if model.filter != filter {
                                Capsule().stroke(Theme.line, lineWidth: 1)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 18)
            .padding(.bottom, 12)
        }
    }

    private func chipColor(_ filter: LibraryFilter) -> Color {
        guard model.filter == filter else { return .clear }
        return filter == .live ? Theme.live : Theme.ink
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
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    if let banner = model.banner {
                        Text(banner)
                            .font(.footnote)
                            .foregroundStyle(Theme.danger)
                            .padding(.horizontal, 18)
                    }
                    ForEach(model.sections) { section in
                        Text(section.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Theme.ink)
                            .padding(.horizontal, 18)
                        LazyVGrid(columns: columns, spacing: 2) {
                            ForEach(section.photos) { photo in
                                cell(photo)
                            }
                        }
                    }
                    if model.nextBefore != nil {
                        ProgressView()
                            .tint(Theme.live)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 16)
                            .task(id: model.photos.count) {
                                await model.loadMore()
                            }
                    }
                }
                .padding(.bottom, 12)
            }
            .refreshable { await model.reload() }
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

    private func cell(_ photo: CloudPhoto) -> some View {
        Button { opened = photo } label: { thumb(photo) }
            .buttonStyle(.plain)
        .accessibilityLabel(accessibilityName(photo))
        .contextMenu {
            Button("查看", systemImage: "eye") { opened = photo }
            Button("删除", systemImage: "trash", role: .destructive) { pendingDelete = photo }
        }
        .task(id: photo.id) { await model.loadThumb(photo.id) }
    }

    private func thumb(_ photo: CloudPhoto) -> some View {
        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let image = model.thumbnails.images[photo.id] {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                } else {
                    Theme.elevated
                }
            }
            .clipped()
            .overlay(alignment: .bottomLeading) {
                if photo.kind == .live || photo.kind == .video {
                    Image(systemName: photo.kind == .live ? "livephoto" : "video.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Theme.ink)
                        .padding(5)
                        .background(Theme.bg.opacity(0.82), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .padding(6)
                }
            }
            .contentShape(Rectangle())
    }

    private func accessibilityName(_ photo: CloudPhoto) -> String {
        "\(photo.kind.title) \(YunCeFormat.fullDate(photo.displayDate))"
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
        let running = model.runningJobs
        guard !running.isEmpty else { return nil }
        if running.count == 1 {
            let text = running[0].speedText
            return text.isEmpty ? nil : text
        }
        let rate = running.reduce(0) { $0 + $1.speedBytes }
        if rate > 1 { return YunCeFormat.speed(rate) }
        if running.contains(where: { $0.phase == "正在上传" && !$0.speedText.isEmpty }) {
            return YunCeFormat.speed(rate)
        }
        return nil
    }

    private var uploadStatus: String {
        if model.uploadsPaused {
            return "\(model.waitingCount) 项已暂停"
        }
        if model.runningCount > 1 {
            return "同时上传 \(model.runningCount) 项"
        }
        if let active = model.activeJob {
            return "\(active.title) · \(active.phase)"
        }
        if model.confirmingCount > 0 {
            return "\(model.confirmingCount) 项正在确认"
        }
        let failed = model.failedCount
        if model.waitingCount > 0 {
            return model.waitingForNetwork ? "\(model.waitingCount) 项等待重连" : "\(model.waitingCount) 项等待上传"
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

    private func remove(_ photo: CloudPhoto) async {
        do {
            try await model.delete(photo)
        } catch {
            model.banner = error.localizedDescription
        }
    }

    private func openSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }
}

private struct DeviceMedia: Identifiable, Hashable, Sendable {
    let id: String
    let video: Bool
}

private func loadDeviceMedia() -> [DeviceMedia] {
    let options = PHFetchOptions()
    options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
    options.predicate = NSPredicate(
        format: "mediaType == %d OR mediaType == %d",
        PHAssetMediaType.image.rawValue,
        PHAssetMediaType.video.rawValue
    )
    let result = PHAsset.fetchAssets(with: options)
    var found: [DeviceMedia] = []
    found.reserveCapacity(result.count)
    result.enumerateObjects { asset, _, _ in
        found.append(DeviceMedia(id: asset.localIdentifier, video: asset.mediaType == .video))
    }
    return found
}

private struct DeviceLibraryView: View {
    var onCancel: () -> Void
    var onUpload: ([String]) -> Void

    @State private var items: [DeviceMedia]?
    @State private var selected: Set<String> = []
    @State private var inverted = false
    @State private var preparing = false

    private let columns = [GridItem(.adaptive(minimum: 108), spacing: 2)]
    private var media: [DeviceMedia] { items ?? [] }
    private var selectionCount: Int { inverted ? media.count - selected.count : selected.count }
    private var allSelected: Bool { !media.isEmpty && selectionCount == media.count }

    private var selectionLabel: String {
        if media.isEmpty { return "" }
        if selectionCount == 0 { return "共 \(media.count) 项" }
        return "已选 \(selectionCount)"
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Button("取消", action: onCancel)
                    .foregroundStyle(Theme.ink)
                VStack(spacing: 2) {
                    Text("全部照片")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(Theme.ink)
                        .lineLimit(1)
                    if !selectionLabel.isEmpty {
                        Text(selectionLabel)
                            .font(.caption)
                            .foregroundStyle(Theme.muted)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity)
                Button(allSelected ? "取消全选" : "全选") {
                    inverted = !allSelected
                    selected.removeAll()
                }
                .disabled(media.isEmpty)
                .foregroundStyle(media.isEmpty ? Theme.muted : Theme.ink)
            }
            .buttonStyle(.plain)
            .font(.body)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)

            Group {
                if items == nil {
                    VStack(spacing: 12) {
                        ProgressView()
                            .tint(Theme.live)
                        Text("正在读取")
                            .font(.subheadline)
                            .foregroundStyle(Theme.muted)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if media.isEmpty {
                    Text("相册里没有照片或视频")
                        .font(.system(size: 15))
                        .foregroundStyle(Theme.muted)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVGrid(columns: columns, spacing: 2) {
                            ForEach(media) { item in
                                DeviceCell(item: item, selected: inverted != selected.contains(item.id)) {
                                    if selected.contains(item.id) {
                                        selected.remove(item.id)
                                    } else {
                                        selected.insert(item.id)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .frame(maxHeight: .infinity)

            if !media.isEmpty {
                Rectangle()
                    .fill(Theme.line)
                    .frame(height: 1)
                Button(selectionCount == 0 ? "上传" : "上传 \(selectionCount) 项") {
                    preparing = true
                    let all = inverted, exceptions = selected, snapshot = media
                    Task {
                        let ids = await Task.detached(priority: .userInitiated) {
                            snapshot.compactMap { all != exceptions.contains($0.id) ? $0.id : nil }
                        }.value
                        if preparing { onUpload(ids) }
                    }
                }
                .buttonStyle(LiveButtonStyle(enabled: selectionCount > 0))
                .disabled(selectionCount == 0)
                .padding(.horizontal, 18)
                .padding(.vertical, 12)
            }
        }
        .background(Theme.bg)
        .disabled(preparing)
        .onDisappear { preparing = false }
        .task {
            let loaded = await Task.detached(priority: .userInitiated) {
                loadDeviceMedia()
            }.value
            items = loaded
        }
    }
}

private struct DeviceCell: View {
    let item: DeviceMedia
    let selected: Bool
    let onTap: () -> Void
    @State private var image: UIImage?

    var body: some View {
        Rectangle()
            .fill(Theme.elevated)
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                }
            }
            .clipped()
            .overlay {
                if selected {
                    Color.black.opacity(0.32)
                }
            }
            .overlay(alignment: .bottomLeading) {
                if item.video {
                    Image(systemName: "play.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Theme.ink)
                        .padding(5)
                        .background(Theme.bg.opacity(0.82), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .padding(6)
                }
            }
            .overlay(alignment: .topTrailing) {
                ZStack {
                    Circle()
                        .fill(selected ? Theme.ink : Color.white.opacity(0.92))
                    Circle()
                        .stroke(selected ? Theme.ink : Color.black.opacity(0.45), lineWidth: 1.5)
                    if selected {
                        Image(systemName: "checkmark")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(Theme.onLive)
                    }
                }
                .frame(width: 24, height: 24)
                .padding(6)
            }
            .contentShape(Rectangle())
            .accessibilityLabel(selected ? "已选择" : "未选择")
            .onTapGesture(perform: onTap)
            .task(id: item.id) {
                image = await DeviceThumb.load(item.id)
            }
    }
}

private enum DeviceThumb {
    static func load(_ id: String) async -> UIImage? {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject else {
            return nil
        }
        let request = ImageRequest()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let options = PHImageRequestOptions()
                options.deliveryMode = .highQualityFormat
                options.resizeMode = .fast
                options.isNetworkAccessAllowed = true
                let requestID = PHImageManager.default().requestImage(
                    for: asset,
                    targetSize: CGSize(width: 360, height: 360),
                    contentMode: .aspectFill,
                    options: options
                ) { image, info in
                    if (info?[PHImageCancelledKey] as? Bool) == true {
                        request.resume(continuation, nil)
                        return
                    }
                    request.resume(continuation, image)
                }
                request.store(requestID)
            }
        } onCancel: {
            request.cancel()
        }
    }
}

private final class ImageRequest: @unchecked Sendable {
    private let lock = NSLock()
    private var requestID: PHImageRequestID = PHInvalidImageRequestID
    private var resumed = false

    func store(_ id: PHImageRequestID) {
        lock.lock()
        requestID = id
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        let id = requestID
        lock.unlock()
        if id != PHInvalidImageRequestID {
            PHImageManager.default().cancelImageRequest(id)
        }
    }

    func resume(_ continuation: CheckedContinuation<UIImage?, Never>, _ image: UIImage?) {
        lock.lock()
        defer { lock.unlock() }
        guard !resumed else { return }
        resumed = true
        continuation.resume(returning: image)
    }
}
