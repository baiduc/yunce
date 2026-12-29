import Observation
import BackgroundTasks
import ImageIO
import Network
import Photos
import SwiftUI

struct DeviceMedia: Identifiable, Hashable, Sendable {
    let id: String
    let kind: PhotoKind

    static func read() -> [DeviceMedia] {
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
        result.enumerateObjects { asset, _, stop in
            if Task.isCancelled {
                stop.pointee = true
                return
            }
            let kind: PhotoKind
            if asset.mediaType == .video {
                kind = .video
            } else if asset.mediaSubtypes.contains(.photoLive) {
                kind = .live
            } else {
                kind = .image
            }
            found.append(DeviceMedia(id: asset.localIdentifier, kind: kind))
        }
        return found
    }
}

@MainActor
@Observable
final class ThumbnailStore {
    var images: [String: UIImage] = [:]
    private var order: [String] = []
    private var bytes = 0
    private var epoch = 0
    private var inflight: Set<String> = []
    private var failed: Set<String> = []
    private var active = 0
    private var waiters: ArraySlice<CheckedContinuation<Void, Never>> = []
    // 导出目录会在上传后删除。只短暂保留最近的预览数据，等总览显示时再解码。
    private let uploadedPreviews: NSCache<NSString, NSData> = {
        let cache = NSCache<NSString, NSData>()
        cache.countLimit = 96
        cache.totalCostLimit = 8 * 1024 * 1024
        return cache
    }()

    func retainUploadedPreview(_ photo: CloudPhoto, from bundle: ExportBundle) async {
        guard !photo.deduped, !Task.isCancelled, images[photo.id] == nil else { return }
        let thumbnail = photo.hasThumbnail == false ? nil : bundle.thumbnailURL
        guard let file = thumbnail ?? (photo.hasImage ? bundle.imageURL : nil) else { return }
        let version = epoch
        let data = await Task.detached(priority: .utility) { () -> Data? in
            guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  size > 0, size <= 300 * 1024 else { return nil }
            return try? Data(contentsOf: file)
        }.value
        guard version == epoch, !Task.isCancelled, let data, !data.isEmpty else { return }
        uploadedPreviews.setObject(data as NSData, forKey: photo.id as NSString, cost: data.count)
    }

    func load(photo: CloudPhoto, fetch: (MediaRole) async throws -> URL) async {
        let id = photo.id
        let version = epoch
        guard images[id] == nil, !failed.contains(id), !Task.isCancelled else { return }
        if active >= 4 {
            await withCheckedContinuation { waiters.append($0) }
        } else {
            active += 1
        }
        defer {
            if waiters.isEmpty { active -= 1 } else { waiters.removeFirst().resume() }
        }
        guard version == epoch, !Task.isCancelled, images[id] == nil, inflight.insert(id).inserted else { return }
        defer { inflight.remove(id) }
        if let preview = uploadedPreviews.object(forKey: id as NSString) {
            uploadedPreviews.removeObject(forKey: id as NSString)
            let data = preview as Data
            let image = await Task.detached(priority: .utility) {
                Self.preview(CGImageSourceCreateWithData(data as CFData, nil), limit: 320)
            }.value
            guard epoch == version else { return }
            if let image {
                remember(id, image)
                return
            }
            // 本地预览不可解码时，仍按正常流程获取服务器文件。
        }
        var roles: [MediaRole] = photo.hasThumbnail == false ? [] : [.thumbnail]
        if photo.hasImage { roles.append(.image) }
        for role in roles {
            if Task.isCancelled { return }
            guard let file = try? await fetch(role) else { continue }
            let image = await Task.detached(priority: .utility) { Self.preview(file, limit: 320) }.value
            guard epoch == version else { return }
            if let image {
                remember(id, image)
                return
            }
        }
        if !Task.isCancelled && version == epoch { failed.insert(id) }
    }

    nonisolated static func preview(_ file: URL, limit: Int) -> UIImage? {
        preview(CGImageSourceCreateWithURL(file as CFURL, nil), limit: limit)
    }

    nonisolated private static func preview(_ source: CGImageSource?, limit: Int) -> UIImage? {
        guard let source else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: limit
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: image)
    }

    private func remember(_ id: String, _ image: UIImage) {
        guard let bitmap = image.cgImage else { return }
        bytes += bitmap.bytesPerRow * bitmap.height
        images[id] = image
        order.append(id)
        while bytes > 32 * 1024 * 1024 && order.count > 1 {
            remove(order[0])
        }
    }

    func retryFailed() { failed.removeAll() }

    func remove(_ id: String) {
        uploadedPreviews.removeObject(forKey: id as NSString)
        if let image = images.removeValue(forKey: id)?.cgImage { bytes -= image.bytesPerRow * image.height }
        order.removeAll { $0 == id }
        failed.remove(id)
    }

    func clear() {
        epoch += 1
        bytes = 0
        uploadedPreviews.removeAllObjects()
        images.removeAll()
        order.removeAll()
        failed.removeAll()
    }
}

@MainActor
@Observable
final class LibraryBatch {
    enum Action: String { case download = "下载", delete = "删除" }
    let action: Action
    let count: Int
    var current = 0
    var progress = 0.0
    var stopping = false

    init(_ action: Action, count: Int) {
        self.action = action
        self.count = count
    }
}

// 每秒随速率更新一次。只控制何时补充新任务，不暂停已经在传的文件。
private struct UploadParallelism {
    private var ceiling = UploadLimits.transfers.upperBound
    private var seconds = 0
    private var uneven = 0
    private var stableWindows = 0
    private var finished = false

    func limit(_ maximum: Int) -> Int { min(ceiling, maximum) }

    // 小文件可能在两次采样之间就传完，下一秒仍应计作有进展。
    mutating func noteCompletion() { finished = true }

    mutating func sample(maximum: Int, active: Int, moving: Int, stalled: Int) -> Int {
        let current = limit(maximum)
        let progressed = moving > 0 || finished
        finished = false
        // 刚降档时先等多出的任务自然完成。全线停顿交给原有断点重连处理。
        guard maximum > 2, active == current, progressed else { return current }
        if stalled > 0 { uneven += 1 }
        seconds += 1
        guard seconds == 6 else { return current }

        // 6 秒内有 3 次部分连接停顿，少补一路。连续两轮平稳再加回一路。
        stableWindows = uneven <= 1 && current < maximum ? stableWindows + 1 : 0
        if uneven >= 3 && current > 2 { ceiling = current - 1 }
        if stableWindows == 2 {
            ceiling = current + 1
            stableWindows = 0
        }
        seconds = 0
        uneven = 0
        return limit(maximum)
    }
}

@MainActor
@Observable
final class AppModel {
    enum Phase {
        case booting
        case connect
        case library
    }

    var phase: Phase = .booting
    var serverURL: String
    var linking: String?
    private(set) var photos: [CloudPhoto] = []
    private(set) var sections: [PhotoSection] = []
    @ObservationIgnored private var byPhoto: [String: CloudPhoto] = [:]
    @ObservationIgnored private var uploadsDuringFetch: [String: CloudPhoto]?

    private func resetPhotos() {
        photos.removeAll()
        sections.removeAll()
        byPhoto.removeAll()
    }

    private func appendPage(_ page: [CloudPhoto]) {
        let fresh = page.filter { photo in
            guard byPhoto[photo.id] == nil else { return false }
            byPhoto[photo.id] = photo
            return true
        }
        // 重复上传补齐时间后，之前已显示的项目可能排到这一页中间。
        if let first = fresh.first, let last = photos.last, first.isNewer(than: last) {
            for photo in fresh { insertSorted(photo) }
            return
        }
        photos.append(contentsOf: fresh)
        for section in fresh.groupedByDay() {
            if let index = sections.indices.last, sections[index].day == section.day {
                sections[index].photos.append(contentsOf: section.photos)
            } else {
                sections.append(section)
            }
        }
    }

    private func insertionIndex<T>(_ list: [T], before: (T) -> Bool) -> Int {
        var low = 0, high = list.count
        while low < high {
            let mid = low + (high - low) / 2
            if before(list[mid]) { high = mid } else { low = mid + 1 }
        }
        return low
    }

    func photoIndex(_ id: String) -> Int? {
        guard let photo = byPhoto[id] else { return nil }
        let index = insertionIndex(photos) { other in
            photo.displayDate == other.displayDate ? photo.id >= other.id : photo.displayDate > other.displayDate
        }
        return photos.indices.contains(index) && photos[index].id == id ? index : nil
    }

    var total = 0
    var liveCount = 0
    var filter: LibraryFilter = .all
    private(set) var uploadDevices: [UploadDevice]?
    private(set) var deviceFilter: UploadDevice?
    @ObservationIgnored private var deviceRefresh: Task<Void, Never>?
    @ObservationIgnored private var deviceNameRevision = 0
    var isLoading = false
    var isLoadingMore = false
    var nextBefore: String?
    var banner: String?
    private(set) var libraryBatch: LibraryBatch?
    private(set) var uploads: ArraySlice<UploadJob> = []
    private(set) var failedCount = 0
    @ObservationIgnored private var jobs: [UUID: UploadJob] = [:]
    @ObservationIgnored private var byLocal: [String: UUID] = [:]
    private var enqueueEpoch = 0
    var logs: [UploadLogLine] = []
    var submittingLogs = false
    private(set) var libraryAccess = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    private(set) var libraryRevision = 0
    private(set) var preloadLibrary: Bool
    @ObservationIgnored private var libraryRead: Task<[DeviceMedia], Never>?
    var uploadConcurrency: Int
    @ObservationIgnored private var parallelism = UploadParallelism()
    let thumbnails = ThumbnailStore()

    private let client: APIClient
    private let defaults = UserDefaults.standard
    private var bootstrapped = false
    @ObservationIgnored private var restoration: Task<Void, Never>?
    private var restoreAfterUnlock = false
    @ObservationIgnored private lazy var uploadStore = UploadQueueStore { [weak self] message in
        Task { @MainActor in
            self?.log(message)
            self?.banner = message
        }
    }
    @ObservationIgnored private var reconnectTask: Task<Void, Never>?
    @ObservationIgnored private var pathMonitor: NWPathMonitor?
    private(set) var waitingForNetwork = false
    private(set) var uploadsPaused = false
    private var reconnectDelay = 5
    private var generation = 0
    private var queue: ArraySlice<UUID> = []
    private var pendingChecks: ArraySlice<UUID> = []
    private var inflight: [UUID: InflightWork] = [:]
    private var sending: Set<UUID> = []
    private var retryWaiters: [(id: UUID, slot: CheckedContinuation<Void, Never>)] = []
    private var checking: Set<UUID> = []
    private var confirming: Set<UUID> = []
    private var confirmationWaiters: ArraySlice<(id: UUID, slot: CheckedContinuation<Void, Never>)> = []
    private var tokenSeed = 0
    private var speedMarks: [UUID: (time: Date, bytes: Int64)] = [:]
    private var speedTick: Task<Void, Never>?
    @ObservationIgnored private var fileTasks: [String: Task<URL, Error>] = [:]
    @ObservationIgnored private var observers: [String: [UUID: (Double) -> Void]] = [:]
    private let backgroundGate = BackgroundGate()
    static let processingID = "com.yunce.photo.resume-uploads"
    @ObservationIgnored private var processingTask: BGTask?
    private var requestedProcessing = false
    private var announcedBackground = false
    private var connecting = false

    private enum Keys {
        static let server = "yunce.serverURL"
        static let uploadDevice = "yunce.uploadDeviceID"
        static let concurrency = "yunce.uploadConcurrency"
        static let preloadLibrary = "yunce.preloadLibrary"
        static let pausedServer = "yunce.pausedUploadServer"
    }

    init() {
        let stored = UserDefaults.standard
        let savedID = stored.string(forKey: Keys.uploadDevice).flatMap { UUID(uuidString: $0) }
        let id = (savedID ?? UUID()).uuidString.lowercased()
        if savedID == nil { stored.set(id, forKey: Keys.uploadDevice) }
        let name = UploadDevice.modelName(fallback: UIDevice.current.model)
        client = APIClient(device: UploadDevice(id: id, name: name))
        let server = stored.string(forKey: Keys.server) ?? ""
        preloadLibrary = stored.bool(forKey: Keys.preloadLibrary)
        serverURL = server
        let savedConcurrency = stored.integer(forKey: Keys.concurrency)
        uploadConcurrency = savedConcurrency == 0 ? UploadLimits.defaultTransfers : UploadLimits.clamped(savedConcurrency)
        uploadsPaused = !server.isEmpty && stored.string(forKey: Keys.pausedServer) == server
    }

    func bootstrap() async {
        guard !bootstrapped else { return }
        bootstrapped = true
        await prepareUploads()
        if phase == .library { await reload() }
    }

    // 系统可能先唤醒 AppDelegate，此时 SwiftUI 的根视图还没出现。
    func prepareUploads() async {
        if let restoration {
            await restoration.value
            return
        }
        let task = Task { @MainActor in await self.restoreUploads() }
        restoration = task
        await task.value
    }

    private func restoreUploads() async {
        guard ServerURL.normalize(serverURL) != nil else {
            phase = .connect
            return
        }
        UploadSession.shared.reconnect()
        let loaded = await uploadStore.load(server: serverURL)
        if loaded == nil, !UIApplication.shared.isProtectedDataAvailable {
            restoreAfterUnlock = true
            backgroundGate.end()
            finishProcessing(success: false)
            return
        }
        let rows = loaded ?? []
        let active = await UploadSession.shared.activeUploads()
        var attached: [(UUID, URLSessionTask)] = []
        for start in stride(from: 0, to: rows.count, by: 256) {
            let end = min(start + 256, rows.count)
            let batch = rows[start..<end].map { UploadJob(restoring: $0) }
            var pending: [UUID] = []
            for job in batch {
                jobs[job.id] = job
                byLocal[job.localIdentifier] = job.id
                if let session = job.uploadSession, let task = active[session] {
                    job.error = nil
                    if uploadsPaused {
                        task.cancel()
                        pending.append(job.id)
                    } else {
                        attached.append((job.id, task))
                    }
                } else if job.error == nil {
                    pending.append(job.id)
                } else {
                    failedCount += 1
                }
            }
            schedulePending(pending)
            uploads.append(contentsOf: batch)
            await Task.yield()
        }
        if loaded != nil {
            Task.detached(priority: .utility) {
                PhotoArchive.sweepExports(keeping: Set(rows.compactMap(\.exportFolder)))
            }
        }
        phase = .library
        for (id, task) in attached {
            launch(id, restoring: task)
        }
        if !rows.isEmpty { log("已恢复 \(rows.count) 个上传任务") }
        if loaded == nil && uploadsPaused { return }
        fillSlots()
    }

    func noteBackground() {
        guard !uploadsPaused, hasPendingUpload else { return }
        beginBackgroundWindow()
        scheduleProcessing()
        guard !announcedBackground else { return }
        announcedBackground = true
        log("进入后台，已提交的文件由系统继续传输")
    }

    func noteForeground() {
        refreshLibraryAccess()
        if restoreAfterUnlock, UIApplication.shared.isProtectedDataAvailable { dataAvailable() }
        let paused = backgroundGate.takeYield()
        announcedBackground = false
        finishProcessing(success: true)
        guard !uploadsPaused, phase == .library, hasPendingUpload || paused else { return }
        if paused {
            log("回到前台，继续上传")
        }
        resumeUploads()
    }

    func dataAvailable() {
        if restoreAfterUnlock {
            restoreAfterUnlock = false
            restoration = nil
            Task { @MainActor in
                await self.prepareUploads()
                if self.phase == .library && self.bootstrapped { await self.reload() }
            }
        } else if waitingForNetwork {
            resumeUploads()
        }
    }

    func connect(code: String) async -> String? {
        guard !connecting else { return nil }
        let urls = ServerURL.candidates(from: code)
        guard !urls.isEmpty else {
            return "请扫描电脑页面上的二维码，或输入页面上的地址。"
        }
        connecting = true
        defer { connecting = false }
        linking = urls
            .map { ServerURL.canonical($0.absoluteString) ?? $0.absoluteString }
            .joined(separator: "\n")
        let client = self.client
        let winner: URL? = await withTaskGroup(of: URL?.self) { group in
            for url in urls {
                group.addTask {
                    await client.probe(base: url) ? url : nil
                }
            }
            for await found in group {
                if let found {
                    group.cancelAll()
                    return found
                }
            }
            return nil
        }
        linking = nil
        guard let winner else {
            let count = urls.count
            return "试过 \(count) 个地址，都连不上。请确认云册已启动。局域网要在同一个网络；公网要放行这个端口。"
        }
        let label = ServerURL.canonical(winner.absoluteString) ?? winner.absoluteString
        serverURL = label
        defaults.set(label, forKey: Keys.server)
        phase = .library
        await reload()
        return nil
    }

    func forgetServer() {
        setUploadsPaused(false)
        stopReconnect()
        pathMonitor?.cancel()
        pathMonitor = nil
        uploadStore.clear()
        let pending = uploads
        let base = sessionContext()
        for job in pending {
            discardUpload(job, base: base)
        }
        serverURL = ""
        linking = nil
        defaults.removeObject(forKey: Keys.server)
        resetPhotos()
        total = 0
        liveCount = 0
        filter = .all
        deviceFilter = nil
        uploadDevices = nil
        deviceRefresh?.cancel()
        uploadsDuringFetch = nil
        nextBefore = nil
        isLoading = false
        isLoadingMore = false
        phase = .connect
        refreshLibraryAccess()
        queue = []
        pendingChecks = []
        enqueueEpoch += 1
        jobs.removeAll()
        byLocal.removeAll()
        failedCount = 0
        uploads = []
        logs = []
        speedMarks = [:]
        cancelInflight()
        banner = nil
        generation += 1
        thumbnails.clear()
    }

    func reload() async {
        guard libraryBatch == nil else { return }
        generation += 1
        isLoadingMore = false
        let current = generation
        thumbnails.retryFailed()
        isLoading = true
        defer { if current == self.generation { isLoading = false } }
        await fetch(reset: true, generation: current)
    }

    func loadMore(silently: Bool = false) async {
        guard libraryBatch == nil, !isLoading, !isLoadingMore, nextBefore != nil else { return }
        let current = generation
        isLoadingMore = true
        defer { if current == generation { isLoadingMore = false } }
        await fetch(reset: false, generation: current, silently: silently)
    }

    func setFilter(_ newFilter: LibraryFilter, device: UploadDevice?) async {
        guard libraryBatch == nil, newFilter != filter || device?.id != deviceFilter?.id else { return }
        if let device, device.id != deviceFilter?.id, uploadDevices?.contains(where: { $0.id == device.id }) != true { return }
        filter = newFilter
        deviceFilter = device
        resetPhotos()
        nextBefore = nil
        await reload()
    }

    func renameDevice(_ device: UploadDevice, name: String) async throws {
        guard let base = sessionContext() else { throw APIError.badURL }
        let choices = try await client.renameDevice(base: base, id: device.id, name: name)
        guard base == sessionContext() else { return }
        deviceRefresh?.cancel()
        deviceNameRevision += 1
        updateDevices(choices)
    }

    private func updateDevices(_ choices: [UploadDevice]?) {
        uploadDevices = choices
        if let selected = deviceFilter {
            deviceFilter = choices?.first { $0.id == selected.id } ?? selected
        }
    }

    private func refreshDeviceChoices() {
        guard uploadDevices != nil, let base = sessionContext() else { return }
        deviceRefresh?.cancel()
        deviceRefresh = Task {
            do {
                try await Task.sleep(for: .milliseconds(500))
                let page = try await client.listPhotos(base: base, kind: nil, deviceID: nil, before: nil, limit: 1)
                if !Task.isCancelled, base == sessionContext(), let devices = page.devices {
                    updateDevices(devices)
                }
            } catch {
                // 下次刷新相册时会重新同步菜单。
            }
        }
    }

    var canReadLibrary: Bool { libraryAccess == .authorized || libraryAccess == .limited }

    func ensureLibraryAccess() async -> Bool {
        if PHPhotoLibrary.authorizationStatus(for: .readWrite) == .notDetermined {
            _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        }
        if libraryAccess != PHPhotoLibrary.authorizationStatus(for: .readWrite) { refreshLibraryAccess() }
        return canReadLibrary
    }

    func setPreloadLibrary(_ enabled: Bool) {
        preloadLibrary = enabled
        defaults.set(enabled, forKey: Keys.preloadLibrary)
        refreshLibraryAccess()
    }

    func refreshLibraryAccess() {
        libraryAccess = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        libraryRead?.cancel()
        libraryRead = nil
        libraryRevision += 1
        prepareDeviceLibrary()
    }

    // 预读只保留本机标识和类型，选择页可以直接复用尚未结束的查询。
    func prepareDeviceLibrary() {
        guard phase == .library, preloadLibrary, canReadLibrary, libraryRead == nil else { return }
        libraryRead = Task.detached(priority: .utility) { DeviceMedia.read() }
    }

    func deviceMedia() async -> [DeviceMedia] {
        guard canReadLibrary else { return [] }
        if let libraryRead { return await libraryRead.value }
        let read = Task.detached(priority: .userInitiated) { DeviceMedia.read() }
        return await withTaskCancellationHandler {
            await read.value
        } onCancel: {
            read.cancel()
        }
    }

    func loadThumb(_ id: String) async {
        guard let photo = byPhoto[id] else { return }
        await thumbnails.load(photo: photo) { role in
            try await self.file(photo, role: role) { _ in }
        }
    }

    var waitingCount: Int { queue.count + pendingChecks.count + retryWaiters.count }
    var checkingCount: Int { checking.count }
    var confirmingCount: Int { confirming.count + confirmationWaiters.count }
    var runningJobs: [UploadJob] { sending.compactMap { jobs[$0] } }
    var activeJob: UploadJob? { sending.first.flatMap { jobs[$0] } }

    func isRunning(_ id: UUID) -> Bool {
        sending.contains(id)
    }

    var runningCount: Int { sending.count }

    func setUploadConcurrency(_ value: Int) {
        let next = UploadLimits.clamped(value)
        guard next != uploadConcurrency else { return }
        uploadConcurrency = next
        parallelism = UploadParallelism()
        defaults.set(next, forKey: Keys.concurrency)
        log("同时上传改为 \(next) 路")
        ensureDrain()
    }

    func enqueue(localIdentifiers: [String]) {
        let epoch = enqueueEpoch
        Task {
            var added = 0
            for start in stride(from: 0, to: localIdentifiers.count, by: 256) {
                guard epoch == enqueueEpoch, phase == .library else { return }
                let end = min(start + 256, localIdentifiers.count)
                var batch: [UploadJob] = []
                for local in localIdentifiers[start..<end] {
                    if let id = byLocal[local], let job = jobs[id] {
                        if job.error != nil { retry(job) }
                        continue
                    }
                    let job = UploadJob(localIdentifier: local)
                    jobs[job.id] = job
                    byLocal[local] = job.id
                    batch.append(job)
                }
                queue.append(contentsOf: batch.map(\.id))
                uploads.append(contentsOf: batch)
                uploadStore.save(batch.map(\.stored), server: serverURL)
                added += batch.count
                fillSlots()
                await Task.yield()
            }
            if added > 0 { log("加入队列 \(added) 项，当前等待 \(waitingCount) 项") }
        }
    }

    func resolveTitle(_ job: UploadJob) async {
        guard job.title == "照片" else { return }
        let local = job.localIdentifier
        let name = await Task.detached(priority: .utility) { PhotoArchive.previewTitle(for: local) }.value
        if !Task.isCancelled && jobs[job.id] != nil { job.title = name }
    }

    private func removeJob(_ id: UUID) {
        guard let job = jobs.removeValue(forKey: id) else { return }
        uploadStore.remove([id], server: serverURL)
        if job.error != nil { failedCount -= 1 }
        byLocal[job.localIdentifier] = nil
        if uploads.first?.id == id {
            uploads.removeFirst()
        } else if let index = uploads.firstIndex(where: { $0.id == id }) {
            uploads.remove(at: index)
        }
        if uploads.isEmpty { uploads = [] }
    }

    func retry(_ job: UploadJob) {
        guard jobs[job.id] != nil, job.error != nil else { return }
        failedCount -= 1
        job.error = nil
        job.phase = "等待上传"
        uploadStore.save([job.stored], server: serverURL)
        schedulePending([job.id])
        ensureDrain()
    }

    func cancelJob(_ id: UUID, quiet: Bool = false) {
        let job = jobs[id]
        let title = job?.title ?? "照片"
        if let job {
            discardUpload(job, base: sessionContext())
        }
        let running = inflight[id] != nil
        cancelWork(id)
        removeJob(id)
        queue.removeAll { $0 == id }
        pendingChecks.removeAll { $0 == id }
        speedMarks[id] = nil
        if running {
            if !quiet { log("已跳过正在处理的\(title)，继续下一项") }
        } else if !quiet {
            log("已取消 \(title)")
        }
        ensureDrain()
    }

    private func setUploadsPaused(_ paused: Bool) {
        guard uploadsPaused != paused else { return }
        uploadsPaused = paused
        if paused {
            defaults.set(serverURL, forKey: Keys.pausedServer)
        } else {
            defaults.removeObject(forKey: Keys.pausedServer)
        }
    }

    func pauseAllUploads() {
        guard !uploadsPaused, hasPendingUpload else { return }
        setUploadsPaused(true)
        stopReconnect()
        pathMonitor?.cancel()
        pathMonitor = nil

        // 保留原片、指纹和服务器会话，继续时先核对断点。
        let active = inflight.sorted { $0.value.token < $1.value.token }
        let pending = Set(queue).union(pendingChecks)
        var interrupted: [UUID] = []
        for (id, _) in active {
            guard let job = jobs[id], job.error == nil else { continue }
            // 网络中断时 requeue 可能已把任务放回队首，完成回调尚未移出 inflight。
            if pending.contains(id) { continue }
            job.phase = "等待上传"
            job.speedText = ""
            job.speedBytes = 0
            interrupted.append(id)
        }
        cancelInflight()
        speedMarks.removeAll()
        schedulePending(interrupted, first: true)
        if queue.isEmpty && pendingChecks.isEmpty {
            setUploadsPaused(false)
            return
        }
        log("已全部暂停，保留 \(waitingCount) 项上传任务")
    }

    func resumeAllUploads() {
        guard uploadsPaused else { return }
        setUploadsPaused(false)
        reconnectDelay = 5
        log("继续全部上传，先核对服务器断点")
        resumeUploads()
    }

    // 网络、前台和系统唤醒都能触发重连，只有用户操作可以解除手动暂停。
    func resumeUploads() {
        guard !uploadsPaused else { return }
        stopReconnect()
        ensureDrain()
    }

    func cancelQueued() {
        enqueueEpoch += 1
        let retries = retryWaiters.map { $0.id }
        let waiting = Set(queue).union(pendingChecks).union(retries)
        for id in retries { cancelWork(id) }
        queue.removeAll()
        pendingChecks.removeAll()
        let cancelled = uploads.filter { waiting.contains($0.id) }
        uploadStore.remove(Array(waiting), server: serverURL)
        let base = sessionContext()
        for job in cancelled {
            jobs[job.id] = nil
            byLocal[job.localIdentifier] = nil
            discardUpload(job, base: base)
        }
        uploads.removeAll { waiting.contains($0.id) }
        if !cancelled.isEmpty {
            log("已取消 \(cancelled.count) 个等待中的任务")
        }
        ensureDrain()
    }

    private func removeFromTimeline(_ photo: CloudPhoto) {
        photos.removeAll { $0.id == photo.id }
        byPhoto[photo.id] = nil
        let day = Calendar.current.startOfDay(for: photo.displayDate)
        if let i = sections.firstIndex(where: { $0.day == day }) {
            sections[i].photos.removeAll { $0.id == photo.id }
            if sections[i].photos.isEmpty { sections.remove(at: i) }
        }
    }

    func delete(_ photo: CloudPhoto) async throws {
        guard let context = sessionContext() else { throw APIError.badURL }
        try await client.delete(photoID: photo.id, base: context)
        guard context == sessionContext() else { return }
        removeFromTimeline(byPhoto[photo.id] ?? photo)
        refreshDeviceChoices()
        total = max(0, total - 1)
        if photo.kind == .live { liveCount = max(0, liveCount - 1) }
        thumbnails.remove(photo.id)
        await Task.detached(priority: .utility) { MediaCache.remove(photo.id) }.value
    }

    func file(_ photo: CloudPhoto, role: MediaRole, progress: @escaping (Double) -> Void) async throws -> URL {
        guard let remote = remoteURL(photo, role: role) else { throw APIError.badURL }
        let key = remote.absoluteString
        let token = UUID()
        observers[key, default: [:]][token] = progress
        defer {
            observers[key]?[token] = nil
            if observers[key]?.isEmpty == true { observers[key] = nil }
        }
        if let existing = fileTasks[key] { return try await existing.value }
        let task = Task<URL, Error> {
            defer { self.fileTasks[key] = nil }
            let file = MediaCache.file(id: photo.id, name: role.filename(for: photo))
            let report: (Double) -> Void = { value in
                Task { @MainActor in
                    self.observers[key]?.values.forEach { $0(value) }
                }
            }
            if role == .video {
                return try await VideoRanges.shared.save(remote: remote, file: file, progress: report)
            }
            return try await self.client.download(url: remote, to: file, progress: report)
        }
        fileTasks[key] = task
        return try await task.value
    }

    func saveToLibrary(_ photo: CloudPhoto, refresh: Bool = true, progress: @escaping (Double) -> Void) async throws -> PhotoArchive.Saved {
        var image: URL?
        var video: URL?
        if photo.kind != .video {
            image = try await file(photo, role: .image) { progress($0 * (photo.kind == .live ? 0.45 : 0.95)) }
        }
        if photo.kind != .image {
            video = try await file(photo, role: .video) { progress(photo.kind == .live ? 0.45 + $0 * 0.5 : $0 * 0.95) }
        }
        progress(0.95)
        let result = try await PhotoArchive.save(photo, image: image, video: video)
        if refresh { refreshLibraryAccess() }
        return result
    }

    func processSelection(
        _ items: [CloudPhoto], action: LibraryBatch.Action, didFinish: (String) -> Void
    ) async -> String? {
        guard libraryBatch == nil, !items.isEmpty, phase == .library else { return nil }
        guard items.allSatisfy({ byPhoto[$0.id] != nil }) else { return "相册已更新，请重新确认所选项目。" }
        let batch = LibraryBatch(action, count: items.count)
        libraryBatch = batch
        defer { libraryBatch = nil }
        // 让批处理开始前的刷新、分页结果失效，避免已删除的项目被旧响应重新插回列表。
        generation += 1
        let revision = generation
        uploadsDuringFetch = nil
        isLoading = false
        isLoadingMore = false
        if action == .download, !(await ensureLibraryAccess()) {
            return "没有保存权限。请在系统设置中允许云册访问照片。"
        }
        var finished = 0
        var failed = 0
        var separate = 0
        var firstError: String?
        for (index, item) in items.enumerated() {
            guard !Task.isCancelled, !batch.stopping, generation == revision else { break }
            batch.current = index + 1
            batch.progress = 0
            do {
                switch action {
                case .download:
                    let saved = try await saveToLibrary(item, refresh: false) { fraction in
                        if batch.current == index + 1 { batch.progress = fraction }
                    }
                    if case .separate = saved { separate += 1 }
                case .delete:
                    try await delete(item)
                }
                finished += 1
                didFinish(item.id)
            } catch is CancellationError {
                break
            } catch {
                failed += 1
                if firstError == nil { firstError = error.localizedDescription }
                if action == .download && !canReadLibrary { break }
            }
            batch.progress = 1
        }
        guard revision == generation else { return nil }
        if action == .download && finished > 0 { refreshLibraryAccess() }
        if action == .delete && photos.isEmpty && nextBefore != nil {
            // 删光已加载的项目后，列表底部触发分页的视图已不存在。
            await fetch(reset: true, generation: revision)
        }
        let remaining = items.count - finished - failed
        var summary = action == .download ? "已保存到相册 \(finished) 项。" : "已从云册删除 \(finished) 项。"
        if separate > 0 { summary += "\n其中 \(separate) 张实况图已分开保存为照片和视频。" }
        if failed > 0 { summary += "\n\(failed) 项失败，仍保留选中。" }
        if remaining > 0 { summary += "\n已停止，\(remaining) 项未处理。" }
        if let firstError { summary += "\n\(firstError)" }
        return summary
    }

    func cacheSizeText() async -> String {
        await Task.detached(priority: .utility) { MediaCache.byteCount().fileSizeText }.value
    }

    func clearCache() async {
        await Task.detached(priority: .utility) { MediaCache.clear() }.value
        thumbnails.clear()
        banner = "已清除本机缓存，云端照片还在"
    }

    private func fetch(reset: Bool, generation: Int, silently: Bool = false) async {
        guard let context = sessionContext() else {
            if !silently { banner = APIError.badURL.errorDescription }
            return
        }
        uploadsDuringFetch = [:]
        let namesAtStart = deviceNameRevision
        defer { if generation == self.generation { uploadsDuringFetch = nil } }
        do {
            let page = try await client.listPhotos(
                base: context,
                kind: filter.kindQuery,
                deviceID: deviceFilter?.id,
                before: reset ? nil : nextBefore
            )
            guard generation == self.generation else { return }
            if namesAtStart == deviceNameRevision { updateDevices(page.devices) }
            if deviceFilter != nil && page.devices == nil {
                // 旧服务器会忽略设备参数，重新从全部设备的第一页开始。
                deviceFilter = nil
                resetPhotos()
                nextBefore = nil
                await fetch(reset: true, generation: generation, silently: silently)
                return
            }
            if reset {
                resetPhotos()
                banner = nil
            }
            appendPage(page.items)
            nextBefore = page.nextBefore
            // 列表快照可能早于同时完成的上传，不能将更新过设备的照片覆盖回旧状态。
            if let changes = uploadsDuringFetch, !changes.isEmpty {
                total = max(total, page.total)
                liveCount = max(liveCount, page.liveCount)
                for photo in changes.values { place(photo, countNew: false) }
            } else {
                total = page.total
                liveCount = page.liveCount
            }
        } catch is CancellationError {
            return
        } catch {
            guard !silently, generation == self.generation else { return }
            banner = error.localizedDescription
        }
    }

    private func ensureDrain() { fillSlots() }

    // 暂停、重连或进程重启后，已有会话先走独立的核对队列。
    // 只有服务器明确要求补传字节时，才通过 beginTransfer 取得发送名额。
    private func schedulePending(_ ids: [UUID], first: Bool = false) {
        var resume: [UUID] = []
        var fresh: [UUID] = []
        for id in ids {
            if jobs[id]?.uploadSession != nil { resume.append(id) }
            else { fresh.append(id) }
        }
        if first {
            pendingChecks.insert(contentsOf: resume, at: pendingChecks.startIndex)
            queue.insert(contentsOf: fresh, at: queue.startIndex)
        } else {
            pendingChecks.append(contentsOf: resume)
            queue.append(contentsOf: fresh)
        }
    }

    private func fillSlots() {
        // 启动恢复会分批让出主线程，必须先把系统仍在传输的任务计入并发。
        guard phase != .booting else { return }
        if !hasPendingUpload {
            parallelism = UploadParallelism()
            setUploadsPaused(false)
            stopReconnect()
            reconnectDelay = 5
            stopSpeedTick()
            pathMonitor?.cancel()
            pathMonitor = nil
            queue = []
            pendingChecks = []
            endBackgroundWindow()
            return
        }
        guard !uploadsPaused else { return }
        startPathMonitor()
        // 已交完文件的任务只排确认请求，不占用下一批上传的名额或连接。
        while confirming.count < UploadLimits.confirmations && !confirmationWaiters.isEmpty {
            let waiter = confirmationWaiters.removeFirst()
            confirming.insert(waiter.id)
            waiter.slot.resume()
        }
        if backgroundGate.yielded || waitingForNetwork {
            if inflight.isEmpty {
                backgroundGate.end()
                finishProcessing(success: false)
            }
            return
        }
        // 独立核对断点，即使确认请求已满也能找出需要续传的文件。
        while checking.count < uploadConcurrency && !pendingChecks.isEmpty && retryWaiters.isEmpty {
            let id = pendingChecks.removeFirst()
            guard let job = jobs[id], job.error == nil else { continue }
            if inflight[id] != nil {
                pendingChecks.append(id)
                break
            }
            launch(id, checkingSession: true)
        }
        while sending.count < parallelism.limit(uploadConcurrency) {
            // 优先恢复需要补传的任务，保留原会话、导出文件和重试次数。
            if !retryWaiters.isEmpty {
                let waiter = retryWaiters.removeFirst()
                sending.insert(waiter.id)
                ensureSpeedTick()
                waiter.slot.resume()
                continue
            }
            guard !queue.isEmpty else { break }
            let id = queue.removeFirst()
            guard let job = jobs[id], job.error == nil else { continue }
            if inflight[id] != nil {
                queue.append(id)
                break
            }
            launch(id)
        }
        if inflight.isEmpty {
            endBackgroundWindow()
            queue = []
            pendingChecks = []
            return
        }
        beginBackgroundWindow()
    }

    private func launch(_ jobID: UUID, restoring: URLSessionTask? = nil, checkingSession: Bool = false) {
        guard !uploadsPaused else { return }
        var needsConfirmation = false
        if let restoring {
            needsConfirmation = (restoring.originalRequest ?? restoring.currentRequest)?.url?.lastPathComponent == "complete"
            jobs[jobID]?.phase = needsConfirmation ? "正在确认" : "正在上传"
            if needsConfirmation { jobs[jobID]?.progress = 1 }
        } else if checkingSession {
            jobs[jobID]?.phase = "正在核对"
        }
        tokenSeed += 1
        let token = tokenSeed
        let task = Task { @MainActor in
            await self.uploadOne(jobID, token: token, restoring: restoring)
            guard self.inflight[jobID]?.token == token else { return }
            self.inflight[jobID] = nil
            self.sending.remove(jobID)
            self.checking.remove(jobID)
            self.confirming.remove(jobID)
            self.fillSlots()
        }
        inflight[jobID] = InflightWork(token: token, task: task, restoredTransfer: restoring)
        if checkingSession {
            checking.insert(jobID)
        } else if needsConfirmation {
            confirming.insert(jobID)
        } else {
            sending.insert(jobID)
            ensureSpeedTick()
        }
    }

    private func uploadOne(_ jobID: UUID, token: Int, restoring: URLSessionTask?) async {
        guard inflight[jobID]?.token == token, let job = jobs[jobID] else { return }
        guard phase == .library, let context = sessionContext() else {
            failUpload(jobID, token: token, "还没有连上电脑")
            return
        }
        do {
            // 上次进程退出时交给系统的请求仍可能在传。等待其结束后再查服务器断点。
            if let restoring {
                try await UploadSession.shared.waitForTransfer(restoring) { sent, expected in
                    DispatchQueue.main.async {
                        self.noteBytes(jobID, token: token, sent: sent, expected: expected)
                    }
                }
            }
            try Task.checkCancellation()
            if backgroundGate.yielded {
                requeue(jobID, token: token)
                return
            }
            let photo = try await transfer(job, token: token, base: context)
            try Task.checkCancellation()
            guard inflight[jobID]?.token == token, self.phase == .library else { return }
            reconnectDelay = 5
            if photo.deduped {
                updateUpload(jobID, token: token, phase: "已在云册", progress: 1)
                await Task.yield()
                guard inflight[jobID]?.token == token else { return }
            } else {
                log("\(self.jobTitle(jobID))：上传完成")
            }
            clearSpeed(jobID)
            removeJob(jobID)
            removeExport(job)
            if let session = job.uploadSession, photo.deduped {
                Task { await self.client.deleteUpload(id: session, base: context) }
            }
            uploadsDuringFetch?[photo.id] = photo
            place(photo)
        } catch is CancellationError {
            guard inflight[jobID]?.token == token else { return }
            clearSpeed(jobID)
            requeue(jobID, token: token)
            return
        } catch {
            guard inflight[jobID]?.token == token else { return }
            clearSpeed(jobID)
            if shouldRetryLater(error) {
                if !sending.contains(jobID) && !sending.isEmpty {
                    // 单个断点核对或确认超时，不应让仍在发送的队列一起等重连。
                    try? await Task.sleep(for: .seconds(5))
                    guard !Task.isCancelled, inflight[jobID]?.token == token else { return }
                } else {
                    waitForConnection()
                }
                requeue(jobID, token: token)
                return
            } else if backgroundGate.yielded {
                requeue(jobID, token: token)
                return
            }
            failUpload(jobID, token: token, error.localizedDescription)
        }
    }

    private func transfer(_ job: UploadJob, token: Int, base: URL) async throws -> CloudPhoto {
        // 上次确认回复可能丢失，即使系统已清理本机导出缓存，也先检查是否已经归档。
        let previous = job.uploadSession == nil ? nil : job.digest
        if let previous, let photo = try await client.storedCopy(of: nil, base: base, digest: previous) {
            return photo
        }
        try Task.checkCancellation()
        await resolveTitle(job)
        try Task.checkCancellation()
        let bundle = try await preparedExport(jobID: job.id, token: token, identifier: job.localIdentifier)
        try Task.checkCancellation()
        if sending.contains(job.id) {
            updateUpload(job.id, token: token, phase: "正在核对", progress: job.bytesExpected > 0 ? job.progress : 0.72)
        }
        let digest: String
        if let cached = job.digest {
            digest = cached
        } else {
            let hashing = Task.detached(priority: .utility) {
                try ContentDigest.hex(kind: bundle.kind, image: bundle.imageURL, video: bundle.videoURL)
            }
            digest = try await withTaskCancellationHandler {
                try await hashing.value
            } onCancel: {
                hashing.cancel()
            }
            try Task.checkCancellation()
            job.digest = digest
            uploadStore.save([job.stored], server: serverURL)
        }
        if previous != digest, let photo = try await client.storedCopy(of: bundle, base: base, digest: digest) {
            return photo
        }
        try Task.checkCancellation()
        return try await sendParts(jobID: job.id, token: token, bundle: bundle, base: base, digest: digest)
    }

    private func preparedExport(jobID: UUID, token: Int, identifier: String) async throws -> ExportBundle {
        if let directory = PhotoArchive.exportDirectory(jobs[jobID]?.exportFolder) {
            if let saved = await Task.detached(priority: .utility, operation: { Self.loadExport(at: directory) }).value {
                return saved
            }
            try Task.checkCancellation()
            // 锁屏时暂时无法读取的原片仍可能完整，等解锁后再判断。
            if !UIApplication.shared.isProtectedDataAvailable { throw CocoaError(.fileReadNoPermission) }
            Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: directory) }
        }
        jobs[jobID]?.digest = nil
        jobs[jobID]?.exportFolder = nil
        updateUpload(jobID, token: token, phase: "正在读取原文件", progress: 0.02)
        let exported = try await PhotoArchive.export(localIdentifier: identifier) { phase, value in
            self.updateUpload(jobID, token: token, phase: phase, progress: value * 0.7)
        }
        guard inflight[jobID]?.token == token else {
            try? FileManager.default.removeItem(at: exported.directory)
            throw CancellationError()
        }
        await Task.detached(priority: .utility) { Self.storeExport(exported) }.value
        guard inflight[jobID]?.token == token, let job = jobs[jobID] else {
            try? FileManager.default.removeItem(at: exported.directory)
            throw CancellationError()
        }
        job.exportFolder = exported.directory.lastPathComponent
        uploadStore.save([job.stored], server: serverURL)
        return exported
    }

    private func sendParts(jobID: UUID, token: Int, bundle: ExportBundle, base: URL, digest: String) async throws -> CloudPhoto {
        var session = jobs[jobID]?.uploadSession
        if session == nil {
            session = UUID().uuidString
            if let job = jobs[jobID] {
                job.uploadSession = session
            }
        }
        guard var session else { throw CancellationError() }
        var restarted = false
        while true {
            // 先持久化服务器会话，再允许系统接管传输。
            guard inflight[jobID]?.token == token, let job = jobs[jobID] else { throw CancellationError() }
            uploadStore.save([job.stored], server: serverURL)
            await uploadStore.flush()
            try Task.checkCancellation()
            do {
                let photo = try await client.uploadParts(session: session, digest: digest, bundle: bundle, base: base) { sent, total in
                    try await self.beginTransfer(jobID, token: token, sent: sent, expected: total)
                } beforeConfirmation: { total in
                    try await self.beginConfirming(jobID, token: token, total: total)
                } progress: { sent, expected in
                    // 进度和重连后的断点按产生顺序更新，避免旧进度盖过新断点。
                    DispatchQueue.main.async {
                        self.noteBytes(jobID, token: token, sent: sent, expected: expected)
                    }
                } trace: { message in
                    Task { @MainActor in
                        guard self.inflight[jobID]?.token == token else { return }
                        self.log("\(self.jobTitle(jobID))：\(message)")
                    }
                }
                await thumbnails.retainUploadedPreview(photo, from: bundle)
                return photo
            } catch is UploadSessionMismatch {
                try Task.checkCancellation()
                guard inflight[jobID]?.token == token else { throw CancellationError() }
                if restarted {
                    throw APIError.server(status: 409, message: "文件与已有会话不一致")
                }
                restarted = true
                let previous = session
                session = UUID().uuidString
                if let job = jobs[jobID], inflight[jobID]?.token == token {
                    job.uploadSession = session
                }
                Task { await self.client.deleteUpload(id: previous, base: base) }
            }
        }
    }

    private func removeExport(_ job: UploadJob) {
        if let directory = PhotoArchive.exportDirectory(job.exportFolder) {
            Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: directory) }
        }
    }

    private func discardUpload(_ job: UploadJob, base: URL?) {
        removeExport(job)
        guard let session = job.uploadSession, let base else { return }
        UploadSession.shared.cancel(session: session)
        Task { await self.client.deleteUpload(id: session, base: base) }
    }

    nonisolated private static func storeExport(_ bundle: ExportBundle) {
        var object: [String: Any] = [
            "kind": bundle.kind.rawValue,
            "width": bundle.width,
            "height": bundle.height
        ]
        for (key, source) in [("image", bundle.imageURL), ("video", bundle.videoURL), ("thumbnail", bundle.thumbnailURL)] {
            guard let source else { continue }
            object[key] = source.lastPathComponent
            object[key + "Size"] = try? source.resourceValues(forKeys: [.fileSizeKey]).fileSize
        }
        if let name = bundle.imageFilename { object["imageFilename"] = name }
        if let name = bundle.videoFilename { object["videoFilename"] = name }
        if let type = bundle.imageType { object["imageType"] = type }
        if let type = bundle.videoType { object["videoType"] = type }
        if let duration = bundle.duration { object["duration"] = duration }
        if let takenAt = bundle.takenAt { object["takenAt"] = YunCeFormat.iso8601(takenAt) }
        if let contentID = bundle.contentID { object["contentID"] = contentID }
        if let latitude = bundle.latitude { object["latitude"] = latitude }
        if let longitude = bundle.longitude { object["longitude"] = longitude }
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return }
        try? data.write(to: bundle.directory.appendingPathComponent("export.json"), options: .atomic)
    }

    nonisolated private static func loadExport(at directory: URL) -> ExportBundle? {
        let manifest = directory.appendingPathComponent("export.json")
        guard let data = try? Data(contentsOf: manifest),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let kindName = object["kind"] as? String,
              let kind = PhotoKind(rawValue: kindName) else { return nil }
        func file(_ key: String) -> URL? {
            guard let name = object[key] as? String, !name.isEmpty,
                  name == URL(fileURLWithPath: name).lastPathComponent, name != ".", name != ".." else { return nil }
            let url = directory.appendingPathComponent(name)
            guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 0,
                  size == (object[key + "Size"] as? NSNumber)?.intValue else { return nil }
            return url
        }
        let image = file("image")
        let video = file("video")
        let thumbnail = file("thumbnail")
        if kind != .video, image == nil { return nil }
        if kind != .image, video == nil { return nil }
        if object["thumbnail"] != nil, thumbnail == nil { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return ExportBundle(
            directory: directory,
            kind: kind,
            imageURL: image,
            videoURL: video,
            thumbnailURL: thumbnail,
            imageFilename: object["imageFilename"] as? String,
            videoFilename: object["videoFilename"] as? String,
            imageType: object["imageType"] as? String,
            videoType: object["videoType"] as? String,
            width: (object["width"] as? NSNumber)?.intValue ?? 0,
            height: (object["height"] as? NSNumber)?.intValue ?? 0,
            duration: (object["duration"] as? NSNumber)?.doubleValue,
            takenAt: (object["takenAt"] as? String).flatMap { formatter.date(from: $0) },
            contentID: object["contentID"] as? String,
            latitude: (object["latitude"] as? NSNumber)?.doubleValue,
            longitude: (object["longitude"] as? NSNumber)?.doubleValue
        )
    }

    private func beginTransfer(_ id: UUID, token: Int, sent: Int64, expected: Int64) async throws {
        try Task.checkCancellation()
        guard inflight[id]?.token == token, let job = jobs[id] else { throw CancellationError() }
        if !sending.contains(id) {
            checking.remove(id)
            confirming.remove(id)
            job.phase = "等待续传"
            job.bytesSent = sent
            job.progress = Double(sent) / Double(expected)
            await withCheckedContinuation { (slot: CheckedContinuation<Void, Never>) in
                retryWaiters.append((id, slot))
                fillSlots()
            }
            try Task.checkCancellation()
            guard inflight[id]?.token == token, sending.contains(id) else { throw CancellationError() }
        }
        noteBytes(id, token: token, sent: sent, expected: expected)
    }

    private func noteBytes(_ id: UUID, token: Int, sent: Int64, expected: Int64) {
        guard inflight[id]?.token == token, let job = jobs[id] else { return }
        guard sending.contains(id), job.error == nil else { return }
        // 断点可能落后于系统发送计数。保留旧峰值会让重传期间的每秒速率一直为零。
        if speedMarks[id] == nil || sent < job.bytesSent {
            speedMarks[id] = (Date(), sent)
            job.speedBytes = 0
            job.speedText = ""
        }
        let fraction = expected > 0 ? min(max(Double(sent) / Double(expected), 0), 1) : job.progress
        if job.bytesSent != sent { job.bytesSent = sent }
        let total = max(expected, 0)
        if job.bytesExpected != total { job.bytesExpected = total }
        if job.phase != "正在上传" { job.phase = "正在上传" }
        if job.progress != fraction { job.progress = fraction }
    }

    private func ensureSpeedTick() {
        guard speedTick == nil else { return }
        speedTick = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                if Task.isCancelled { return }
                self.refreshSpeeds()
            }
        }
    }

    private func stopSpeedTick() {
        speedTick?.cancel()
        speedTick = nil
    }

    private func refreshSpeeds() {
        guard !sending.isEmpty else {
            stopSpeedTick()
            return
        }
        let now = Date()
        var moving = 0
        var stalled = 0
        for id in sending {
            guard let job = jobs[id],
                  job.phase == "正在上传" else { continue }
            let sent = job.bytesSent
            guard let mark = speedMarks[id] else {
                speedMarks[id] = (now, sent)
                continue
            }
            let elapsed = now.timeIntervalSince(mark.time)
            guard elapsed >= 0.9 else { continue }
            let delta = sent - mark.bytes
            if delta > 0 {
                moving += 1
            } else if sent > 0 && sent < job.bytesExpected {
                stalled += 1
            }
            let rate = delta > 0 ? Double(delta) / elapsed : 0
            job.speedBytes = rate
            job.speedText = YunCeFormat.speed(rate)
            speedMarks[id] = (now, sent)
        }
        guard !queue.isEmpty || !retryWaiters.isEmpty || !pendingChecks.isEmpty else { return }
        let previous = parallelism.limit(uploadConcurrency)
        let next = parallelism.sample(maximum: uploadConcurrency, active: sending.count, moving: moving, stalled: stalled)
        guard next != previous else { return }
        log(next < previous ? "部分传输反复停顿，后续暂按 \(next) 路上传" : "传输已趋稳，恢复到 \(next) 路上传")
        if next > previous { fillSlots() }
    }

    private func beginConfirming(_ id: UUID, token: Int, total: Int64) async throws {
        try Task.checkCancellation()
        guard inflight[id]?.token == token, let job = jobs[id] else { throw CancellationError() }
        if sending.remove(id) != nil, job.phase == "正在上传" { parallelism.noteCompletion() }
        checking.remove(id)
        job.bytesSent = total
        job.bytesExpected = total
        job.progress = 1
        job.speedText = ""
        job.speedBytes = 0
        speedMarks[id] = nil
        job.phase = "正在确认"
        log("\(job.title)：正在确认")
        if confirming.contains(id) { return }
        await withCheckedContinuation { (slot: CheckedContinuation<Void, Never>) in
            confirmationWaiters.append((id, slot))
            fillSlots()
        }
        try Task.checkCancellation()
        guard inflight[id]?.token == token, confirming.contains(id) else { throw CancellationError() }
    }

    private func clearSpeed(_ id: UUID) {
        speedMarks[id] = nil
    }

    private func jobTitle(_ id: UUID) -> String {
        jobs[id]?.title ?? "照片"
    }

    private func cancelWork(_ id: UUID) {
        guard let work = inflight.removeValue(forKey: id) else { return }
        sending.remove(id)
        checking.remove(id)
        confirming.remove(id)
        work.task.cancel()
        // 冷启动接管的任务由旧进程创建，只取消这次接管的对象，避免误伤刚恢复的新请求。
        work.restoredTransfer?.cancel()
        if let index = retryWaiters.firstIndex(where: { $0.id == id }) {
            retryWaiters.remove(at: index).slot.resume()
        }
        if let index = confirmationWaiters.firstIndex(where: { $0.id == id }) {
            confirmationWaiters.remove(at: index).slot.resume()
        }
    }

    private func cancelInflight() {
        parallelism = UploadParallelism()
        for waiter in confirmationWaiters { waiter.slot.resume() }
        confirmationWaiters = []
        for id in Array(inflight.keys) { cancelWork(id) }
        stopSpeedTick()
        endBackgroundWindow()
    }

    private func place(_ photo: CloudPhoto, countNew: Bool = true) {
        if let devices = photo.devices, var choices = uploadDevices {
            for device in devices {
                if let index = choices.firstIndex(where: { $0.id == device.id }) {
                    choices[index] = device
                } else {
                    choices.append(device)
                }
                if deviceFilter?.id == device.id { deviceFilter = device }
            }
            let added = choices.count != uploadDevices?.count
            if choices != uploadDevices { uploadDevices = choices }
            if added || (photo.deduped && choices.contains(UploadDevice.unknown)) {
                refreshDeviceChoices()
            }
        }
        let previous = byPhoto[photo.id]
        if let previous {
            if previous.devices == photo.devices && previous.takenAt == photo.takenAt { return }
            removeFromTimeline(previous)
        } else if countNew && !photo.deduped {
            total += 1
            if photo.kind == .live { liveCount += 1 }
        }
        guard (filter == .all || filter.rawValue == photo.kind.rawValue), photo.matches(deviceFilter) else {
            // 旧照片补上上传设备后会从“未知设备”移出。
            if previous != nil && photos.isEmpty && nextBefore != nil {
                Task { await self.loadMore() }
            }
            return
        }
        insertSorted(photo, skipBeyondPage: previous == nil && nextBefore != nil)
    }

    private func insertSorted(_ photo: CloudPhoto, skipBeyondPage: Bool = false) {
        let index = insertionIndex(photos, before: photo.isNewer(than:))
        if index == photos.count && skipBeyondPage { return }
        byPhoto[photo.id] = photo
        photos.insert(photo, at: index)
        let day = Calendar.current.startOfDay(for: photo.displayDate)
        let section = insertionIndex(sections) { $0.day <= day }
        if section < sections.count && sections[section].day == day {
            let offset = insertionIndex(sections[section].photos, before: photo.isNewer(than:))
            sections[section].photos.insert(photo, at: offset)
        } else {
            sections.insert(PhotoSection(day: day, photos: [photo]), at: section)
        }
    }

    private func updateUpload(_ id: UUID, token: Int, phase: String, progress: Double) {
        guard inflight[id]?.token == token, let job = jobs[id] else { return }
        let previous = job.phase
        if (!sending.contains(id) || previous == "正在核对" || previous == "正在上传") &&
            (phase.hasPrefix("正在导出") || phase == "正在生成预览" || phase == "正在准备上传") { return }
        job.phase = phase
        job.progress = min(max(progress, 0), 1)
        if previous != phase {
            log("\(job.title)：\(phase)")
        }
    }

    private func failUpload(_ id: UUID, token: Int, _ message: String) {
        guard inflight[id]?.token == token, let job = jobs[id] else { return }
        if job.error == nil { failedCount += 1 }
        job.phase = "上传失败"
        job.error = message
        job.speedText = ""
        uploadStore.save([job.stored], server: serverURL)
        log("\(job.title)：失败，\(message)")
    }

    private func log(_ message: String) {
        logs.append(UploadLogLine(time: Date(), message: message))
        if logs.count > 800 {
            logs.removeFirst(logs.count - 800)
        }
    }

    var hasPendingUpload: Bool {
        !inflight.isEmpty || !queue.isEmpty || !pendingChecks.isEmpty
    }

    private func startPathMonitor() {
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        pathMonitor = monitor
        monitor.pathUpdateHandler = { [weak self, weak monitor] path in
            guard path.status == .satisfied else { return }
            Task { @MainActor in
                guard let self, let monitor, self.pathMonitor === monitor, self.waitingForNetwork else { return }
                self.resumeUploads()
            }
        }
        monitor.start(queue: DispatchQueue(label: "com.yunce.upload-path"))
    }

    private func shouldRetryLater(_ error: Error) -> Bool {
        if let error = error as? URLError { return APIError.transport(error).canResumeUpload }
        if let api = error as? APIError {
            switch api {
            case .transport: return api.canResumeUpload
            case .server(let status, _): return [408, 502, 503, 504].contains(status)
            default: return false
            }
        }
        guard !UIApplication.shared.isProtectedDataAvailable else { return false }
        let failure = error as NSError
        return (failure.domain == NSCocoaErrorDomain && failure.code == NSFileReadNoPermissionError)
            || failure.domain == PHPhotosErrorDomain
    }

    // 同一个服务器离线时只保留一个重连计时器，避免全选后依次导出整本相册。
    private func waitForConnection() {
        guard !waitingForNetwork else { return }
        waitingForNetwork = true
        let delay = reconnectDelay
        reconnectDelay = min(delay * 2, 60)
        log("暂时无法继续上传，\(delay) 秒后重试")
        reconnectTask = Task { @MainActor in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            self.resumeUploads()
        }
    }

    private func stopReconnect() {
        reconnectTask?.cancel()
        reconnectTask = nil
        waitingForNetwork = false
    }

    // 系统分配的处理时间用来导出后续原片，已交给 URLSession 的传输可独立运行。
    func runProcessing(_ task: BGTask) {
        requestedProcessing = false
        guard !uploadsPaused else {
            task.setTaskCompleted(success: true)
            return
        }
        processingTask = task
        backgroundGate.end()
        _ = backgroundGate.takeYield()
        task.expirationHandler = { [weak self, weak task] in
            Task { @MainActor in
                guard let self, let task, self.processingTask === task else { return }
                if UIApplication.shared.applicationState == .background {
                    self.backgroundGate.markYielded()
                }
                self.finishProcessing(success: false)
            }
        }
        Task { @MainActor in
            await self.prepareUploads()
            guard self.processingTask === task else { return }
            self.resumeUploads()
        }
    }

    func wakeForTransfer() {
        guard !uploadsPaused else { return }
        _ = backgroundGate.takeYield()
        beginBackgroundWindow()
        Task { @MainActor in
            await self.prepareUploads()
            self.fillSlots()
        }
    }

    func flushUploads() async {
        await prepareUploads()
        await uploadStore.flush()
    }

    private func scheduleProcessing() {
        guard !uploadsPaused, !requestedProcessing, processingTask == nil, hasPendingUpload else { return }
        let request = BGProcessingTaskRequest(identifier: Self.processingID)
        request.requiresNetworkConnectivity = true
        request.requiresExternalPower = false
        do {
            try BGTaskScheduler.shared.submit(request)
            requestedProcessing = true
        } catch {
            log("系统暂未接受后台处理请求，已提交的传输仍会继续")
        }
    }

    private func finishProcessing(success: Bool) {
        guard let task = processingTask else { return }
        processingTask = nil
        task.expirationHandler = nil
        task.setTaskCompleted(success: success)
        if hasPendingUpload { scheduleProcessing() }
    }

    private func beginBackgroundWindow() {
        guard !uploadsPaused, processingTask == nil else { return }
        if UIApplication.shared.applicationState == .background { scheduleProcessing() }
        backgroundGate.begin(name: "YunCeUpload") { [weak self] in
            Task { @MainActor in
                guard let self, self.hasPendingUpload, !self.uploadsPaused else { return }
                self.log("已提交的文件由系统继续传输，后续文件等系统唤醒后处理")
                self.scheduleProcessing()
            }
        }
    }

    private func endBackgroundWindow() {
        if requestedProcessing {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.processingID)
            requestedProcessing = false
        }
        Task { @MainActor in
            await self.uploadStore.flush()
            guard self.uploadsPaused || !self.hasPendingUpload else { return }
            self.backgroundGate.end()
            self.finishProcessing(success: true)
        }
    }

    private func requeue(_ id: UUID, token: Int) {
        guard inflight[id]?.token == token, let job = jobs[id] else { return }
        sending.remove(id)
        job.phase = waitingForNetwork ? "等待重连" : "等待上传"
        job.error = nil
        job.speedText = ""
        job.speedBytes = 0
        if !queue.contains(id) && !pendingChecks.contains(id) {
            schedulePending([id], first: true)
        }
        log("\(job.title)：已保留上传进度")
    }

    func remoteURL(_ photo: CloudPhoto, role: MediaRole) -> URL? {
        sessionContext()?.appending(path: "v1/photos/\(photo.id)/\(role.pathComponent)")
    }

    func videoPlaybackURL(_ photo: CloudPhoto) -> URL? {
        let local = MediaCache.file(id: photo.id, name: MediaRole.video.filename(for: photo))
        if FileManager.default.fileExists(atPath: local.path) {
            let size = (try? FileManager.default.attributesOfItem(atPath: local.path))?[.size] as? NSNumber
            if let size, size.int64Value > 0 {
                return local
            }
        }
        return remoteURL(photo, role: .video)
    }

    func submitLogs() {
        guard !submittingLogs else { return }
        guard let base = sessionContext() else {
            log("日志没交到电脑：还没有连接")
            return
        }
        let lines = logs.map { ($0.time, $0.message) }
        guard !lines.isEmpty else { return }
        submittingLogs = true
        Task {
            defer { submittingLogs = false }
            do {
                try await client.submitLogs(base: base, lines: lines)
                log("日志已交到电脑")
            } catch {
                log("日志没交到电脑：\(error.localizedDescription)")
            }
        }
    }

    private func sessionContext() -> URL? {
        ServerURL.normalize(serverURL)
    }
}

private struct InflightWork {
    let token: Int
    let task: Task<Void, Never>
    let restoredTransfer: URLSessionTask?
}

private final class BackgroundGate: @unchecked Sendable {
    private let lock = NSLock()
    private var task: UIBackgroundTaskIdentifier = .invalid
    private(set) var yielded = false

    func begin(name: String, onExpire: @escaping () -> Void) {
        lock.lock()
        if yielded || task != .invalid {
            lock.unlock()
            return
        }
        lock.unlock()
        var id: UIBackgroundTaskIdentifier = .invalid
        id = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            self?.markYielded()
            onExpire()
        }
        lock.lock()
        if yielded || task != .invalid {
            lock.unlock()
            if id != .invalid {
                UIApplication.shared.endBackgroundTask(id)
            }
            return
        }
        task = id
        lock.unlock()
    }

    func markYielded() {
        lock.lock()
        yielded = true
        let current = task
        task = .invalid
        lock.unlock()
        if current != .invalid {
            UIApplication.shared.endBackgroundTask(current)
        }
    }

    func end() {
        lock.lock()
        let current = task
        task = .invalid
        lock.unlock()
        if current != .invalid {
            UIApplication.shared.endBackgroundTask(current)
        }
    }

    func takeYield() -> Bool {
        lock.lock()
        let value = yielded
        yielded = false
        lock.unlock()
        return value
    }
}
