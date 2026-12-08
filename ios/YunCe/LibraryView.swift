import Photos
import PhotosUI
import SwiftUI

struct LibraryView: View {
    @Environment(AppModel.self) private var model
    @State private var opened: CloudPhoto?
    @State private var showPicker = false
    @State private var showSettings = false
    @State private var showUploads = false
    @State private var showDenied = false
    @State private var pendingDelete: CloudPhoto?
    @State private var showsChrome = false

    private let columns = [GridItem(.adaptive(minimum: 108), spacing: 2)]

    private var chrome: Bool {
        showsChrome || (model.photos.isEmpty && !model.isLoading)
    }

    var body: some View {
        VStack(spacing: 0) {
            if chrome {
                header
                filters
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
            if chrome, !model.uploads.isEmpty { bottomBar }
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
        .fullScreenCover(item: $opened, onDismiss: { showsChrome = false }) { photo in
            PhotoDetailView(photo: photo)
                .environment(model)
        }
        .onChange(of: model.banner) { _, banner in
            if banner != nil { showsChrome = true }
        }
        .onChange(of: model.uploads.count) { old, new in
            if new > old { showsChrome = true }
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
            .onTapGesture { toggleChrome() }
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
                LazyVStack(alignment: .leading, spacing: chrome ? 18 : 2) {
                    if chrome, let banner = model.banner {
                        Text(banner)
                            .font(.footnote)
                            .foregroundStyle(Theme.danger)
                            .padding(.horizontal, 18)
                    }
                    ForEach(model.photos.groupedByDay()) { section in
                        if chrome {
                            Text(section.title)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Theme.ink)
                                .padding(.horizontal, 18)
                        }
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
            .modifier(LibraryReveal(enabled: !chrome, action: toggleChrome))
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

    private func toggleChrome() {
        withAnimation(.easeInOut(duration: 0.2)) { showsChrome.toggle() }
    }

    private func cell(_ photo: CloudPhoto) -> some View {
        Group {
            if chrome {
                Button { opened = photo } label: { thumb(photo) }
                    .buttonStyle(.plain)
            } else {
                thumb(photo)
            }
        }
        .accessibilityLabel(accessibilityName(photo))
        .contextMenu {
            Button("查看", systemImage: "eye") { opened = photo }
            Button("删除", systemImage: "trash", role: .destructive) { pendingDelete = photo }
        }
        .onAppear { model.loadThumb(photo.id) }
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
                if chrome && (photo.kind == .live || photo.kind == .video) {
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

private struct LibraryReveal: ViewModifier {
    var enabled: Bool
    var action: () -> Void

    func body(content: Content) -> some View {
        if enabled {
            content.onTapGesture(perform: action)
        } else {
            content
        }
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
