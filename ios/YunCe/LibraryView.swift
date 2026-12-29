import Photos
import SwiftUI
import UIKit

struct LibraryView: View {
    @Environment(AppModel.self) private var model
    @State private var opened: CloudPhoto?
    @State private var showPicker = false
    @State private var showSettings = false
    @State private var showUploads = false
    @State private var showDenied = false
    @State private var returnToPicker = false
    @State private var selected: Set<String> = []
    @State private var pendingDelete: [CloudPhoto]?
    @State private var report: (message: String, denied: Bool)?

    private let columns = [GridItem(.adaptive(minimum: 108), spacing: 2)]
    private var selecting: Bool { !selected.isEmpty || model.libraryBatch != nil }
    private var snapshot: [CloudPhoto] { model.photos.filter { selected.contains($0.id) } }

    var body: some View {
        VStack(spacing: 0) {
            if selecting { selectionHeader } else { header }
            filters.disabled(selecting)
            content
                .id(model.deviceFilter?.id)
        }
        .onAppear { model.prepareDeviceLibrary() }
        .onChange(of: !selected.isEmpty && model.libraryBatch == nil ? model.photos : []) {
            guard !selected.isEmpty, model.libraryBatch == nil else { return }
            selected.formIntersection(model.photos.lazy.map(\.id))
            if let pendingDelete, pendingDelete.count != selected.count { self.pendingDelete = nil }
        }
        .onChange(of: model.libraryRevision) {
            if returnToPicker {
                returnToPicker = false
                showPicker = model.canReadLibrary
            }
        }
        .background(Theme.bg)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let batch = model.libraryBatch {
                LibraryBatchProgress(batch: batch)
            } else if selecting {
                selectionBar
            } else {
                LibraryUploadBar { showUploads = true }
            }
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
            .environment(model)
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
            Button("去设置") {
                returnToPicker = true
                openLibrarySettings()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("允许完全访问后，可以浏览整个相册。也可以只授权部分照片和视频。")
        }
        .alert("操作结果", isPresented: Binding(
            get: { report != nil },
            set: { if !$0 { report = nil } }
        ), presenting: report) { result in
            if result.denied { Button("去设置") { openLibrarySettings() } }
            Button("好", role: .cancel) {}
        } message: { result in
            Text(result.message)
        }
        .confirmationDialog(
            "从云册删除 \(pendingDelete?.count ?? 0) 项？",
            isPresented: Binding(
                get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingDelete
        ) { items in
            Button("删除 \(items.count) 项", role: .destructive) { process(items, action: .delete) }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("只删除云册中的文件，无法撤销。手机相册里的原件会保留。")
        }
    }

    private var selectionHeader: some View {
        let allSelected = !model.photos.isEmpty && selected.count == model.photos.count
        let selectAll = model.nextBefore == nil ? "全选" : "全选已加载"
        return HStack {
            Button("取消") { selected.removeAll() }
            Spacer()
            Text("已选 \(selected.count) 项")
                .font(.headline.monospacedDigit())
            Spacer()
            Button(allSelected ? "取消全选" : selectAll) {
                if allSelected {
                    selected.removeAll()
                } else {
                    selected = Set(model.photos.map(\.id))
                }
            }
        }
        .foregroundStyle(Theme.ink)
        .disabled(model.libraryBatch != nil)
        .padding(.horizontal, 18)
        .frame(minHeight: 76)
    }

    private var selectionBar: some View {
        HStack(spacing: 0) {
            Button {
                process(snapshot, action: .download)
            } label: {
                Label("下载", systemImage: "arrow.down.to.line")
                    .foregroundStyle(Theme.ink)
                    .frame(maxWidth: .infinity, minHeight: 52)
                    .contentShape(Rectangle())
            }
            .accessibilityHint("保存到手机相册")
            Button(role: .destructive) {
                pendingDelete = snapshot
            } label: {
                Label("删除", systemImage: "trash")
                    .frame(maxWidth: .infinity, minHeight: 52)
                    .contentShape(Rectangle())
            }
        }
        .font(.body.weight(.medium))
        .background(Theme.bg)
        .overlay(alignment: .top) { Divider() }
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
        VStack(spacing: 0) {
            mediaFilters
            if let devices = model.uploadDevices {
                deviceMenu(devices)
            }
        }
        .padding(.bottom, 10)
    }

    private var mediaFilters: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(LibraryFilter.allCases) { filter in
                    Button {
                        Task { await model.setFilter(filter, device: model.deviceFilter) }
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
            .padding(.vertical, 1)
        }
    }

    private func deviceMenu(_ devices: [UploadDevice]) -> some View {
        let selected = model.deviceFilter
        let title = selected?.name ?? "全部设备"
        return Menu {
            deviceOption(nil)
            ForEach(devices) { device in
                deviceOption(device)
            }
        } label: {
            HStack(spacing: 8) {
                Text("上传设备")
                    .foregroundStyle(Theme.muted)
                    .fixedSize()
                Spacer(minLength: 0)
                Text(title)
                    .fontWeight(.medium)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Image(systemName: "chevron.down")
                    .font(.caption.weight(.semibold))
            }
            .font(.subheadline)
            .foregroundStyle(selected == nil ? Theme.ink : Theme.live)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .padding(.horizontal, 18)
        .accessibilityLabel("上传设备")
        .accessibilityValue(title)
    }

    private func deviceOption(_ device: UploadDevice?) -> some View {
        let title = device?.name ?? "全部设备"
        return Button {
            Task { await model.setFilter(model.filter, device: device) }
        } label: {
            if device?.id == model.deviceFilter?.id {
                Label(title, systemImage: "checkmark")
            } else {
                Text(title)
            }
        }
    }

    private func chipColor(_ filter: LibraryFilter) -> Color {
        guard model.filter == filter else { return .clear }
        return filter == .live ? Theme.live : Theme.ink
    }

    @ViewBuilder
    private var content: some View {
        if (model.isLoading || model.libraryBatch != nil) && model.photos.isEmpty {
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
                    if model.nextBefore != nil && model.libraryBatch == nil {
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
            .refreshable { [selecting] in if !selecting { await model.reload() } }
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
                if model.deviceFilter != nil {
                    Button("查看全部设备") {
                        Task { await model.setFilter(model.filter, device: nil) }
                    }
                    .foregroundStyle(Theme.live)
                    .disabled(selecting)
                }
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
        if model.deviceFilter != nil { return "没有符合条件的内容" }
        return switch model.filter {
        case .all: "相册还是空的"
        case .live: "还没有实况图"
        case .image: "还没有照片"
        case .video: "还没有视频"
        }
    }

    private var emptyMessage: String {
        if model.deviceFilter != nil { return "试试其他分类，或将上传设备切换到「全部设备」。" }
        return switch model.filter {
        case .all: "从 iPhone 相册上传。实况图会保持可以按住播放。"
        case .live: "上传时选一张带实况标记的照片。"
        case .image, .video: "这个分类里还没有内容。"
        }
    }

    private func cell(_ photo: CloudPhoto) -> some View {
        let checked = selected.contains(photo.id)
        return thumb(photo)
            .overlay { if checked { Color.black.opacity(0.32) } }
            .overlay(alignment: .topTrailing) {
                if selecting {
                    Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 24, weight: .medium))
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, .black)
                        .background(Color.black.opacity(0.35), in: Circle())
                        .padding(6)
                }
            }
            .contentShape(Rectangle())
            .gesture(
                LongPressGesture(minimumDuration: 0.35)
                    .exclusively(before: TapGesture())
                    .onEnded { value in
                        switch value {
                        case .first:
                            UISelectionFeedbackGenerator().selectionChanged()
                            toggle(photo)
                        case .second:
                            tap(photo)
                        }
                    }
            )
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilityName(photo))
            .accessibilityAddTraits(checked ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction { tap(photo) }
            .accessibilityAction(named: Text(checked ? "取消选择" : "选择")) { toggle(photo) }
            .disabled(model.libraryBatch != nil)
            .task(id: photo.id) { await model.loadThumb(photo.id) }
    }

    private func tap(_ photo: CloudPhoto) {
        if selecting { toggle(photo) } else { opened = photo }
    }

    private func toggle(_ photo: CloudPhoto) {
        guard model.libraryBatch == nil else { return }
        if !selected.insert(photo.id).inserted { selected.remove(photo.id) }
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

    private func uploadTapped() {
        Task {
            if await model.ensureLibraryAccess() {
                showPicker = true
            } else {
                showDenied = true
            }
        }
    }

    private func process(_ items: [CloudPhoto], action: LibraryBatch.Action) {
        guard !items.isEmpty, model.libraryBatch == nil else { return }
        Task { @MainActor in
            let message = await model.processSelection(items, action: action) { id in
                selected.remove(id)
            }
            if let message {
                report = (message, action == .download && !model.canReadLibrary)
            }
        }
    }
}

// 让进度和速率的变化只更新底栏，避免连带刷新整个总览网格。
private struct LibraryBatchProgress: View {
    let batch: LibraryBatch

    var body: some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Text("正在\(batch.action.rawValue) \(batch.current)/\(batch.count)")
                    .font(.subheadline.monospacedDigit())
                ProgressView(value: Double(max(0, batch.current - 1)) + batch.progress,
                             total: Double(batch.count))
                    .tint(Theme.live)
            }
            Button(batch.stopping ? "本项完成后停止" : "停止后续") { batch.stopping = true }
                .disabled(batch.stopping || batch.current == batch.count)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(Theme.bg)
    }
}

private struct LibraryUploadBar: View {
    @Environment(AppModel.self) private var model
    let onOpen: () -> Void

    var body: some View {
        if !model.uploads.isEmpty { button }
    }

    private var button: some View {
        Button(action: onOpen) {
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
        if model.checkingCount > 0 {
            return "\(model.checkingCount) 项正在核对断点"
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
}

@MainActor
func openLibrarySettings() {
    guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
    UIApplication.shared.open(url)
}

private struct DeviceLibraryView: View {
    @Environment(AppModel.self) private var model
    var onCancel: () -> Void
    var onUpload: ([String]) -> Void

    @State private var items: [DeviceMedia]?
    @State private var loadedRevision: Int?
    @State private var selected: Set<String> = []
    @State private var inverted = false
    @State private var preparing = false
    @State private var drag: SelectionDrag?

    private struct SelectionDrag {
        let anchor: Int
        let original: Set<String>
        var end: Int
    }

    private var ready: Bool { loadedRevision == model.libraryRevision && model.canReadLibrary }
    private var media: [DeviceMedia] { ready ? (items ?? []) : [] }
    private var selectionCount: Int { !ready ? 0 : (inverted ? media.count - selected.count : selected.count) }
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
                    Text(model.libraryAccess == .limited ? "已授权的照片和视频" : "全部照片和视频")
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
                .disabled(media.isEmpty || drag != nil)
                .foregroundStyle(media.isEmpty ? Theme.muted : Theme.ink)
            }
            .buttonStyle(.plain)
            .font(.body)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)

            if model.libraryAccess == .limited {
                Button("仅显示已授权的项目，去设置管理权限") { openLibrarySettings() }
                    .font(.footnote)
                    .foregroundStyle(Theme.ink)
                    .padding(.vertical, 8)
            }

            Group {
                if !ready {
                    VStack(spacing: 12) {
                        ProgressView()
                            .tint(Theme.live)
                        Text("正在读取")
                            .font(.subheadline)
                            .foregroundStyle(Theme.muted)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if media.isEmpty {
                    Text(model.libraryAccess == .limited ? "还没有可访问的照片或视频" : "相册里没有照片或视频")
                        .font(.system(size: 15))
                        .foregroundStyle(Theme.muted)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVGrid(columns: DeviceGridGesture.columns, spacing: DeviceGridGesture.spacing) {
                            ForEach(media) { item in
                                DeviceCell(item: item, selected: inverted != selected.contains(item.id)) {
                                    guard drag == nil else { return }
                                    if selected.contains(item.id) {
                                        selected.remove(item.id)
                                    } else {
                                        selected.insert(item.id)
                                    }
                                }
                            }
                        }
                        .background {
                            DeviceGridGesture(
                                count: media.count,
                                active: drag != nil,
                                select: selectRange,
                                finish: finishSelection
                            )
                        }
                    }
                }
            }
            .frame(maxHeight: .infinity)

            if !media.isEmpty {
                Rectangle()
                    .fill(Theme.line)
                    .frame(height: 1)
                Text("长按并拖动可连选或取消选择")
                    .font(.footnote)
                    .foregroundStyle(Theme.muted)
                    .padding(.top, 8)
                Button(selectionCount == 0 ? "上传" : "上传 \(selectionCount) 项") {
                    preparing = true
                    let all = inverted, exceptions = selected, snapshot = media
                    Task {
                        let ids = await Task.detached(priority: .userInitiated) {
                            snapshot.compactMap { all != exceptions.contains($0.id) ? $0.id : nil }
                        }.value
                        if preparing && ready { onUpload(ids) }
                    }
                }
                .buttonStyle(LiveButtonStyle(enabled: selectionCount > 0))
                .disabled(selectionCount == 0 || drag != nil)
                .padding(.horizontal, 18)
                .padding(.vertical, 12)
            }
        }
        .background(Theme.bg)
        .disabled(preparing)
        .onDisappear {
            finishSelection()
            preparing = false
        }
        .task(id: model.libraryRevision) {
            finishSelection()
            preparing = false
            guard model.canReadLibrary else { onCancel(); return }
            let revision = model.libraryRevision
            let loaded = await model.deviceMedia()
            guard !Task.isCancelled, revision == model.libraryRevision else { return }
            if let previous = items, inverted || !selected.isEmpty {
                let recorded = selected, all = inverted
                let updated = await Task.detached(priority: .userInitiated) {
                    let available = Set(loaded.lazy.map(\.id))
                    var result = recorded.intersection(available)
                    // 保持原来的全选范围，新增或新授权的项目需单独勾选。
                    if all { result.formUnion(available.subtracting(previous.lazy.map(\.id))) }
                    return result
                }.value
                guard !Task.isCancelled, revision == model.libraryRevision else { return }
                selected = updated
            }
            items = loaded
            loadedRevision = revision
        }
    }

    private func selectRange(_ index: Int, beginning: Bool) {
        guard !preparing, media.indices.contains(index) else { return }
        if beginning {
            drag = SelectionDrag(anchor: index, original: selected, end: index)
        }
        guard var gesture = drag, beginning || index != gesture.end else { return }
        // “全选”后 selected 存放例外。两种模式都只需反转起点的集合成员状态。
        let include = !gesture.original.contains(media[gesture.anchor].id)
        let range = min(gesture.anchor, index)...max(gesture.anchor, index)
        var result = selected
        // 只处理两次落点之间的项目，往回拖时恢复它们原来的状态。
        for i in min(gesture.end, index)...max(gesture.end, index) {
            let id = media[i].id
            if range.contains(i) ? include : gesture.original.contains(id) {
                result.insert(id)
            } else {
                result.remove(id)
            }
        }
        selected = result
        gesture.end = index
        drag = gesture
    }

    private func finishSelection() {
        drag = nil
    }
}

// 识别器挂在滚动视图上，起点滑出屏幕、对应的懒加载单元格被回收后仍能继续连选。
private struct DeviceGridGesture: UIViewRepresentable {
    static let spacing: CGFloat = 2
    static let minimum: CGFloat = 108
    static let columns = [GridItem(.adaptive(minimum: minimum), spacing: spacing)]

    let count: Int
    let active: Bool
    let select: (Int, Bool) -> Void
    let finish: () -> Void

    func makeUIView(context: Context) -> Tracker {
        let tracker = Tracker()
        tracker.isUserInteractionEnabled = false
        return tracker
    }

    func updateUIView(_ view: Tracker, context: Context) {
        view.gesture = self
        if !active { view.stop() }
    }

    final class Tracker: UIView {
        var gesture: DeviceGridGesture?
        private weak var scroll: UIScrollView?
        private var ticker: CADisplayLink?
        private var finger = CGPoint.zero
        private var speed: CGFloat = 0
        private var last: Int?
        private lazy var press: UILongPressGestureRecognizer = {
            let recognizer = UILongPressGestureRecognizer(target: self, action: #selector(handlePress))
            recognizer.minimumPressDuration = 0.35
            return recognizer
        }()

        override func didMoveToWindow() {
            super.didMoveToWindow()
            stop()
            scroll?.removeGestureRecognizer(press)
            guard window != nil else { return }
            var ancestor = superview
            while let view = ancestor, !(view is UIScrollView) { ancestor = view.superview }
            scroll = ancestor as? UIScrollView
            scroll?.addGestureRecognizer(press)
        }

        @objc private func handlePress() {
            guard let scroll else { return }
            finger = press.location(in: nil)
            switch press.state {
            case .began:
                updateIndex(beginning: true)
                if last != nil { UISelectionFeedbackGenerator().selectionChanged() }
            case .changed:
                guard last != nil else { return }
                updateIndex(beginning: false)
                let rect = scroll.bounds.inset(by: scroll.adjustedContentInset)
                let y = press.location(in: scroll).y
                let edge = min(52, rect.height / 4)
                guard edge > 0 else { return }
                let distance = max(0, y - rect.maxY + edge) - max(0, rect.minY + edge - y)
                speed = min(1, max(-1, distance / edge)) * 620
                if speed == 0 {
                    stopScrolling()
                } else if ticker == nil {
                    let link = CADisplayLink(target: self, selector: #selector(advance(_:)))
                    link.add(to: .main, forMode: .common)
                    ticker = link
                }
            default:
                stop()
                gesture?.finish()
            }
        }

        @objc private func advance(_ link: CADisplayLink) {
            guard let scroll else { stop(); return }
            let top = -scroll.adjustedContentInset.top
            let bottom = max(top, scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
            let step = speed * CGFloat(link.targetTimestamp - link.timestamp)
            let y = min(bottom, max(top, scroll.contentOffset.y + step))
            guard y != scroll.contentOffset.y else { stopScrolling(); return }
            scroll.contentOffset.y = y
            updateIndex(beginning: false)
        }

        private func updateIndex(beginning: Bool) {
            guard let gesture, let scroll, gesture.count > 0, bounds.width > 0, bounds.height > 0 else { return }
            let point = convert(finger, from: nil)
            if beginning && !bounds.contains(point) { return }
            let gap = DeviceGridGesture.spacing
            let columns = max(1, Int((bounds.width + gap) / (DeviceGridGesture.minimum + gap)))
            let rows = (gesture.count + columns - 1) / columns
            let visible = convert(scroll.bounds.inset(by: scroll.adjustedContentInset), from: scroll)
            let y = min(visible.maxY - 1, max(visible.minY, point.y))
            let x = effectiveUserInterfaceLayoutDirection == .rightToLeft ? bounds.width - point.x : point.x
            let column = min(columns - 1, max(0, Int((x + gap / 2) * CGFloat(columns) / (bounds.width + gap))))
            let row = min(rows - 1, max(0, Int((y + gap / 2) * CGFloat(rows) / (bounds.height + gap))))
            let index = row * columns + column
            if beginning && index >= gesture.count { return }
            let target = min(gesture.count - 1, index)
            guard target != last else { return }
            last = target
            gesture.select(target, beginning)
        }

        private func stopScrolling() {
            ticker?.invalidate()
            ticker = nil
        }

        func stop() {
            stopScrolling()
            last = nil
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
                if item.kind != .image {
                    HStack(spacing: 3) {
                        Image(systemName: item.kind == .live ? "livephoto" : "play.fill")
                        Text(item.kind == .live ? "实况" : "视频")
                    }
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Theme.ink)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                    .background(Theme.bg.opacity(0.82), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .padding(6)
                    .allowsHitTesting(false)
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
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(item.kind.title)
            .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction { onTap() }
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
