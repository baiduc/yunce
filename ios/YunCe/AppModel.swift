import Observation
import ImageIO
import Photos
import SwiftUI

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
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil) else { return nil }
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
        if let image = images.removeValue(forKey: id)?.cgImage { bytes -= image.bytesPerRow * image.height }
        order.removeAll { $0 == id }
        failed.remove(id)
    }

    func clear() {
        epoch += 1
        bytes = 0
        images.removeAll()
        order.removeAll()
        failed.removeAll()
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
    var isLoading = false
    var isLoadingMore = false
    var nextBefore: String?
    var banner: String?
    private(set) var uploads: ArraySlice<UploadJob> = []
    private(set) var failedCount = 0
    @ObservationIgnored private var jobs: [UUID: UploadJob] = [:]
    @ObservationIgnored private var byLocal: [String: UUID] = [:]
    private var enqueueEpoch = 0
    var logs: [UploadLogLine] = []
    var submittingLogs = false
    var libraryLimited = false
    var uploadConcurrency: Int
    let thumbnails = ThumbnailStore()

    private let client = APIClient()
    private let defaults = UserDefaults.standard
    private var bootstrapped = false
    private var generation = 0
    private var queue: ArraySlice<UUID> = []
    private var inflight: [UUID: InflightWork] = [:]
    private var sending: Set<UUID> = []
    private var retryWaiters: [(id: UUID, slot: CheckedContinuation<Void, Never>)] = []
    private let confirmationBuffer = 4
    private var tokenSeed = 0
    private var speedMarks: [UUID: (time: Date, bytes: Int64)] = [:]
    private var speedTick: Task<Void, Never>?
    @ObservationIgnored private var fileTasks: [String: Task<URL, Error>] = [:]
    @ObservationIgnored private var observers: [String: [UUID: (Double) -> Void]] = [:]
    private let backgroundGate = BackgroundGate()
    private var announcedBackground = false
    private var connecting = false

    private enum Keys {
        static let server = "yunce.serverURL"
        static let concurrency = "yunce.uploadConcurrency"
    }

    init() {
        let stored = UserDefaults.standard
        serverURL = stored.string(forKey: Keys.server) ?? ""
        let savedConcurrency = stored.integer(forKey: Keys.concurrency)
        uploadConcurrency = savedConcurrency == 0 ? 1 : min(max(savedConcurrency, 1), 4)
    }

    func bootstrap() async {
        guard !bootstrapped else { return }
        bootstrapped = true
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        libraryLimited = status == .limited
        guard ServerURL.normalize(serverURL) != nil else {
            phase = .connect
            return
        }
        phase = .library
        UploadSession.shared.reconnect()
        await reload()
    }

    func noteBackground() {
        guard hasPendingUpload else { return }
        beginBackgroundWindow()
        guard !announcedBackground else { return }
        announcedBackground = true
        log("进入后台，正在传输的会继续")
    }

    func noteForeground() {
        let paused = backgroundGate.takeYield()
        announcedBackground = false
        guard hasPendingUpload || paused else { return }
        if paused {
            log("回到前台，继续上传")
        }
        resumeUploads()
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
        nextBefore = nil
        phase = .connect
        queue = []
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
        generation += 1
        let current = generation
        thumbnails.retryFailed()
        if photos.isEmpty { isLoading = true }
        defer { if current == self.generation { isLoading = false } }
        await fetch(reset: true, generation: current)
    }

    func loadMore() async {
        guard !isLoading, !isLoadingMore, nextBefore != nil else { return }
        let current = generation
        isLoadingMore = true
        defer { isLoadingMore = false }
        await fetch(reset: false, generation: current)
    }

    func setFilter(_ newFilter: LibraryFilter) async {
        guard newFilter != filter else { return }
        filter = newFilter
        resetPhotos()
        nextBefore = nil
        await reload()
    }

    func ensureLibraryAccess() async -> Bool {
        let current = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        let status: PHAuthorizationStatus
        if current == .notDetermined {
            status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        } else {
            status = current
        }
        libraryLimited = status == .limited
        return status == .authorized || status == .limited
    }

    func loadThumb(_ id: String) async {
        guard let photo = byPhoto[id] else { return }
        await thumbnails.load(photo: photo) { role in
            try await self.file(photo, role: role) { _ in }
        }
    }

    var waitingCount: Int { queue.count + retryWaiters.count }
    var confirmingCount: Int { inflight.keys.filter { jobs[$0]?.phase == "正在确认" }.count }
    var runningJobs: [UploadJob] { sending.compactMap { jobs[$0] } }
    var activeJob: UploadJob? { sending.first.flatMap { jobs[$0] } }

    func isRunning(_ id: UUID) -> Bool {
        sending.contains(id)
    }

    var runningCount: Int { sending.count }

    func setUploadConcurrency(_ value: Int) {
        let next = min(max(value, 1), 4)
        guard next != uploadConcurrency else { return }
        uploadConcurrency = next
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
        queue.append(job.id)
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
        speedMarks[id] = nil
        if running {
            if !quiet { log("已跳过正在处理的\(title)，继续下一项") }
        } else if !quiet {
            log("已取消 \(title)")
        }
        ensureDrain()
    }

    func resumeUploads() {
        ensureDrain()
    }

    func cancelQueued() {
        enqueueEpoch += 1
        let retries = retryWaiters.map { $0.id }
        let waiting = Set(queue).union(retries)
        for id in retries { cancelWork(id) }
        queue.removeAll()
        let cancelled = uploads.filter { waiting.contains($0.id) }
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

    func delete(_ photo: CloudPhoto) async throws {
        guard let context = sessionContext() else { throw APIError.badURL }
        try await client.delete(photoID: photo.id, base: context)
        photos.removeAll { $0.id == photo.id }
        byPhoto[photo.id] = nil
        let day = Calendar.current.startOfDay(for: photo.displayDate)
        if let i = sections.firstIndex(where: { $0.day == day }) {
            sections[i].photos.removeAll { $0.id == photo.id }
            if sections[i].photos.isEmpty { sections.remove(at: i) }
        }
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

    func saveToLibrary(_ photo: CloudPhoto, progress: @escaping (Double) -> Void) async throws -> PhotoArchive.Saved {
        var image: URL?
        var video: URL?
        if photo.kind != .video {
            image = try await file(photo, role: .image) { progress($0 * (photo.kind == .live ? 0.45 : 0.95)) }
        }
        if photo.kind != .image {
            video = try await file(photo, role: .video) { progress(photo.kind == .live ? 0.45 + $0 * 0.5 : $0 * 0.95) }
        }
        progress(0.95)
        return try await PhotoArchive.save(photo, image: image, video: video)
    }

    func cacheSizeText() async -> String {
        await Task.detached(priority: .utility) { MediaCache.byteCount().fileSizeText }.value
    }

    func clearCache() async {
        await Task.detached(priority: .utility) { MediaCache.clear() }.value
        thumbnails.clear()
        banner = "已清除本机缓存，云端照片还在"
    }

    private func fetch(reset: Bool, generation: Int) async {
        guard let context = sessionContext() else {
            banner = APIError.badURL.errorDescription
            return
        }
        do {
            let page = try await client.listPhotos(
                base: context,
                kind: filter.kindQuery,
                before: reset ? nil : nextBefore
            )
            guard generation == self.generation else { return }
            if reset {
                resetPhotos()
                banner = nil
            }
            appendPage(page.items)
            nextBefore = page.nextBefore
            total = page.total
            liveCount = page.liveCount
        } catch let error as APIError {
            guard generation == self.generation else { return }
            banner = error.localizedDescription
        } catch is CancellationError {
            return
        } catch {
            guard generation == self.generation else { return }
            banner = error.localizedDescription
        }
    }

    private func ensureDrain() { fillSlots() }

    private func fillSlots() {
        if backgroundGate.yielded {
            if inflight.isEmpty { endBackgroundWindow() }
            return
        }
        while sending.count < uploadConcurrency {
            // 优先恢复需要补传的任务，保留原会话、导出文件和重试次数。
            if !retryWaiters.isEmpty {
                let waiter = retryWaiters.removeFirst()
                sending.insert(waiter.id)
                ensureSpeedTick()
                waiter.slot.resume()
                continue
            }
            // 确认不占上传槽，但慢磁盘不能让手机无限堆积导出的原片。
            guard !queue.isEmpty, inflight.count < uploadConcurrency + confirmationBuffer else { break }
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
            return
        }
        beginBackgroundWindow()
    }

    private func launch(_ jobID: UUID) {
        tokenSeed += 1
        let token = tokenSeed
        let task = Task { @MainActor in
            await self.uploadOne(jobID, token: token)
            guard self.inflight[jobID]?.token == token else { return }
            self.inflight[jobID] = nil
            self.sending.remove(jobID)
            self.fillSlots()
        }
        inflight[jobID] = InflightWork(token: token, task: task)
        sending.insert(jobID)
        ensureSpeedTick()
    }

    private func uploadOne(_ jobID: UUID, token: Int) async {
        guard inflight[jobID]?.token == token, let job = jobs[jobID] else { return }
        guard phase == .library, let context = sessionContext() else {
            failUpload(jobID, token: token, "还没有连上电脑")
            return
        }
        let identifier = job.localIdentifier
        await resolveTitle(job)
        do {
            try Task.checkCancellation()
            if backgroundGate.yielded {
                requeue(jobID, token: token)
                return
            }
            let exported = try await preparedExport(jobID: jobID, token: token, identifier: identifier)
            try Task.checkCancellation()
            guard inflight[jobID]?.token == token, phase == .library else { return }
            let photo: CloudPhoto
            updateUpload(jobID, token: token, phase: "正在核对", progress: 0.72)
            let digest = try await Task.detached(priority: .utility) {
                try ContentDigest.hex(kind: exported.kind, image: exported.imageURL, video: exported.videoURL)
            }.value
            try Task.checkCancellation()
            if let existing = try await client.storedCopy(of: exported, base: context, digest: digest) {
                photo = existing
            } else {
                try Task.checkCancellation()
                guard inflight[jobID]?.token == token, phase == .library else { return }
                photo = try await sendParts(jobID: jobID, token: token, bundle: exported, base: context, digest: digest)
            }
            try Task.checkCancellation()
            guard inflight[jobID]?.token == token, self.phase == .library else { return }
            if photo.deduped {
                updateUpload(jobID, token: token, phase: "已在云册", progress: 1)
                await Task.yield()
                guard inflight[jobID]?.token == token else { return }
            } else {
                log("\(self.jobTitle(jobID))：上传完成")
            }
            clearSpeed(jobID)
            let session = jobs[jobID]?.uploadSession
            Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: exported.directory) }
            if let session, photo.deduped {
                Task { await self.client.deleteUpload(id: session, base: context) }
            }
            removeJob(jobID)
            place(photo)
        } catch is CancellationError {
            clearSpeed(jobID)
            requeue(jobID, token: token)
            return
        } catch {
            clearSpeed(jobID)
            if backgroundGate.yielded {
                requeue(jobID, token: token)
                return
            }
            failUpload(jobID, token: token, error.localizedDescription)
        }
    }

    private func preparedExport(jobID: UUID, token: Int, identifier: String) async throws -> ExportBundle {
        if let path = jobs[jobID]?.exportDirectory {
            let directory = URL(fileURLWithPath: path, isDirectory: true)
            if let saved = await Task.detached(priority: .utility, operation: { Self.loadExport(at: directory) }).value {
                return saved
            }
            try? FileManager.default.removeItem(at: directory)
        }
        updateUpload(jobID, token: token, phase: "正在读取原文件", progress: 0.02)
        let exported = try await PhotoArchive.export(localIdentifier: identifier) { phase, value in
            self.updateUpload(jobID, token: token, phase: phase, progress: value * 0.7)
        }
        guard inflight[jobID]?.token == token else {
            try? FileManager.default.removeItem(at: exported.directory)
            throw CancellationError()
        }
        await Task.detached(priority: .utility) { Self.storeExport(exported) }.value
        if let job = jobs[jobID] {
            job.exportDirectory = exported.directory.path
        }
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
            do {
                return try await client.uploadParts(session: session, digest: digest, bundle: bundle, base: base) { sent, total in
                    try await self.beginTransfer(jobID, token: token, sent: sent, expected: total)
                } beforeConfirmation: { total in
                    try self.beginConfirming(jobID, token: token, total: total)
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
            } catch is UploadSessionMismatch {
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

    private func discardUpload(_ job: UploadJob, base: URL?) {
        if let path = job.exportDirectory {
            Task.detached(priority: .utility) { try? FileManager.default.removeItem(atPath: path) }
        }
        guard let session = job.uploadSession, let base else { return }
        Task { await self.client.deleteUpload(id: session, base: base) }
    }

    nonisolated private static func storeExport(_ bundle: ExportBundle) {
        var object: [String: Any] = [
            "kind": bundle.kind.rawValue,
            "width": bundle.width,
            "height": bundle.height
        ]
        if let url = bundle.imageURL { object["image"] = url.lastPathComponent }
        if let url = bundle.videoURL { object["video"] = url.lastPathComponent }
        if let url = bundle.thumbnailURL { object["thumbnail"] = url.lastPathComponent }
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
            guard let name = object[key] as? String, !name.isEmpty else { return nil }
            let url = directory.appendingPathComponent(name)
            return FileManager.default.fileExists(atPath: url.path) ? url : nil
        }
        let image = file("image")
        let video = file("video")
        let thumbnail = file("thumbnail")
        if object["image"] != nil, image == nil { return nil }
        if object["video"] != nil, video == nil { return nil }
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
        job.bytesSent = sent
        job.bytesExpected = max(expected, 0)
        job.phase = "正在上传"
        job.progress = fraction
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
            let rate = delta > 0 ? Double(delta) / elapsed : 0
            job.speedBytes = rate
            job.speedText = YunCeFormat.speed(rate)
            speedMarks[id] = (now, sent)
        }
    }

    private func beginConfirming(_ id: UUID, token: Int, total: Int64) throws {
        try Task.checkCancellation()
        guard inflight[id]?.token == token, let job = jobs[id] else { throw CancellationError() }
        guard sending.remove(id) != nil else { return }
        job.bytesSent = total
        job.bytesExpected = total
        job.progress = 1
        job.speedText = ""
        job.speedBytes = 0
        speedMarks[id] = nil
        job.phase = "正在确认"
        log("\(job.title)：正在确认")
        fillSlots()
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
        work.task.cancel()
        if let index = retryWaiters.firstIndex(where: { $0.id == id }) {
            retryWaiters.remove(at: index).slot.resume()
        }
    }

    private func cancelInflight() {
        for id in Array(inflight.keys) { cancelWork(id) }
        stopSpeedTick()
        endBackgroundWindow()
    }

    private func place(_ photo: CloudPhoto) {
        guard byPhoto[photo.id] == nil else { return }
        if !photo.deduped {
            total += 1
            if photo.kind == .live { liveCount += 1 }
        }
        guard filter == .all || filter.rawValue == photo.kind.rawValue else { return }
        func before(_ other: CloudPhoto) -> Bool {
            photo.displayDate == other.displayDate ? photo.id > other.id : photo.displayDate > other.displayDate
        }
        let index = insertionIndex(photos, before: before)
        if index == photos.count && nextBefore != nil { return }
        byPhoto[photo.id] = photo
        photos.insert(photo, at: index)
        let day = Calendar.current.startOfDay(for: photo.displayDate)
        let section = insertionIndex(sections) { $0.day <= day }
        if section < sections.count && sections[section].day == day {
            let offset = insertionIndex(sections[section].photos, before: before)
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
        log("\(job.title)：失败，\(message)")
    }

    private func log(_ message: String) {
        logs.append(UploadLogLine(time: Date(), message: message))
        if logs.count > 800 {
            logs.removeFirst(logs.count - 800)
        }
    }

    private var hasPendingUpload: Bool {
        !inflight.isEmpty || !queue.isEmpty
    }

    private func beginBackgroundWindow() {
        backgroundGate.begin(name: "YunCeUpload") { [weak self] in
            Task { @MainActor in
                self?.log("后台时间用完了，正在传输的会接着传")
            }
        }
    }

    private func endBackgroundWindow() {
        backgroundGate.end()
    }

    private func requeue(_ id: UUID, token: Int) {
        guard inflight[id]?.token == token, let job = jobs[id] else { return }
        sending.remove(id)
        job.phase = "等待上传"
        job.error = nil
        job.speedText = ""
        job.speedBytes = 0
        if !queue.contains(id) {
            queue.insert(id, at: queue.startIndex)
        }
        log("\(job.title)：回到前台后继续")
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
