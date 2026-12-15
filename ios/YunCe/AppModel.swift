import Observation
import Photos
import SwiftUI

@MainActor
@Observable
final class ThumbnailStore {
    var images: [String: UIImage] = [:]
    private var order: [String] = []
    private var inflight: Set<String> = []
    private var failed: Set<String> = []

    func load(photo: CloudPhoto, base: URL, client: APIClient) async {
        let id = photo.id
        guard images[id] == nil, !inflight.contains(id), !failed.contains(id) else { return }
        inflight.insert(id)
        defer { inflight.remove(id) }
        if let image = await fetch(
            base.appending(path: "v1/photos/\(id)/thumbnail"),
            to: MediaCache.file(id: id, name: "thumb.jpg"),
            client: client
        ) {
            remember(id, image)
            return
        }
        if photo.hasImage,
           let image = await fetch(
               base.appending(path: "v1/photos/\(id)/image"),
               to: MediaCache.file(id: id, name: MediaRole.image.filename(for: photo)),
               client: client
           ) {
            remember(id, image)
            return
        }
        failed.insert(id)
    }

    private func fetch(_ url: URL, to destination: URL, client: APIClient) async -> UIImage? {
        guard let file = try? await client.download(url: url, to: destination, progress: { _ in }) else { return nil }
        return UIImage(contentsOfFile: file.path)
    }

    private func remember(_ id: String, _ image: UIImage) {
        images[id] = image
        order.append(id)
        if order.count > 360 {
            for key in order.prefix(120) {
                images.removeValue(forKey: key)
            }
            order.removeFirst(120)
        }
    }

    func remove(_ id: String) {
        images.removeValue(forKey: id)
        order.removeAll { $0 == id }
        failed.remove(id)
    }

    func clear() {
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
    var photos: [CloudPhoto] = []
    var total = 0
    var liveCount = 0
    var filter: LibraryFilter = .all
    var isLoading = false
    var isLoadingMore = false
    var nextBefore: String?
    var banner: String?
    var uploads: [UploadJob] = []
    var logs: [UploadLogLine] = []
    var submittingLogs = false
    var libraryLimited = false
    var uploadConcurrency: Int
    let thumbnails = ThumbnailStore()

    private let client = APIClient()
    private let defaults = UserDefaults.standard
    private var bootstrapped = false
    private var generation = 0
    private var queue: [UUID] = []
    private var draining = false
    private var inflight: [UUID: InflightWork] = [:]
    private var sending: Set<UUID> = []
    private var runTokens: [UUID: Int] = [:]
    private var tokenSeed = 0
    private var speedMarks: [UUID: (time: Date, bytes: Int64)] = [:]
    private var speedTick: Task<Void, Never>?
    private var fileTasks: [String: Task<URL, Error>] = [:]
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
        guard draining || !inflight.isEmpty || hasPendingUpload else { return }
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
        photos = []
        total = 0
        liveCount = 0
        nextBefore = nil
        phase = .connect
        queue = []
        uploads = []
        logs = []
        runTokens = [:]
        speedMarks = [:]
        stopSpeedTick()
        cancelInflight()
        banner = nil
        generation += 1
        thumbnails.clear()
    }

    func reload() async {
        generation += 1
        let current = generation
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
        photos = []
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

    func loadThumb(_ id: String) {
        guard let context = sessionContext() else { return }
        guard let photo = photos.first(where: { $0.id == id }) else { return }
        Task {
            await thumbnails.load(photo: photo, base: context, client: client)
        }
    }

    var waitingCount: Int {
        uploads.filter { $0.error == nil && $0.phase == "等待上传" }.count
    }

    var activeJob: UploadJob? {
        if let sendingJob = uploads.first(where: { sending.contains($0.id) }) {
            return sendingJob
        }
        let ids = Set(inflight.keys)
        guard !ids.isEmpty else { return nil }
        return uploads.first { ids.contains($0.id) }
    }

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
        var indexByID: [String: Int] = [:]
        indexByID.reserveCapacity(uploads.count)
        for (index, job) in uploads.enumerated() where indexByID[job.localIdentifier] == nil {
            indexByID[job.localIdentifier] = index
        }
        var queued = Set(queue)
        var seen = Set<String>()
        seen.reserveCapacity(localIdentifiers.count)
        var accepted: [String] = []
        accepted.reserveCapacity(localIdentifiers.count)
        for id in localIdentifiers {
            if !seen.insert(id).inserted { continue }
            if let index = indexByID[id] {
                guard uploads[index].error != nil else { continue }
                let jobID = uploads[index].id
                uploads[index].error = nil
                uploads[index].phase = "等待上传"
                if queued.insert(jobID).inserted {
                    queue.append(jobID)
                }
                continue
            }
            accepted.append(id)
        }
        guard !accepted.isEmpty else {
            ensureDrain()
            return
        }
        var jobs: [UploadJob] = []
        jobs.reserveCapacity(accepted.count)
        for id in accepted {
            let job = UploadJob(
                id: UUID(),
                localIdentifier: id,
                title: "照片",
                phase: "等待上传",
                progress: 0,
                error: nil
            )
            jobs.append(job)
            queue.append(job.id)
        }
        uploads.append(contentsOf: jobs)
        log("加入队列 \(accepted.count) 项，当前等待 \(waitingCount) 项")
        ensureDrain()
        resolveTitles(accepted)
    }

    private func resolveTitles(_ ids: [String]) {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            var batch: [(String, String)] = []
            batch.reserveCapacity(80)
            func publish() {
                guard !batch.isEmpty else { return }
                let ready = batch
                batch.removeAll(keepingCapacity: true)
                Task { @MainActor [weak self] in
                    self?.applyTitles(ready)
                }
            }
            for id in ids {
                batch.append((id, PhotoArchive.previewTitle(for: id)))
                if batch.count >= 80 { publish() }
            }
            publish()
        }
    }

    private func applyTitles(_ pairs: [(String, String)]) {
        var indexByID: [String: Int] = [:]
        indexByID.reserveCapacity(uploads.count)
        for (index, job) in uploads.enumerated() {
            indexByID[job.localIdentifier] = index
        }
        for (id, title) in pairs {
            guard let index = indexByID[id], uploads[index].title != title else { continue }
            uploads[index].title = title
        }
    }

    func retry(_ job: UploadJob) {
        guard let index = uploads.firstIndex(where: { $0.id == job.id }) else { return }
        uploads[index].error = nil
        uploads[index].phase = "等待上传"
        if !queue.contains(job.id) {
            queue.append(job.id)
        }
        ensureDrain()
    }

    func cancelJob(_ id: UUID, quiet: Bool = false) {
        let job = uploads.first(where: { $0.id == id })
        let title = job?.title ?? "照片"
        if let job {
            discardUpload(job, base: sessionContext())
        }
        let running = inflight.removeValue(forKey: id)
        sending.remove(id)
        uploads.removeAll { $0.id == id }
        queue.removeAll { $0 == id }
        runTokens[id] = nil
        speedMarks[id] = nil
        if let running {
            running.task.cancel()
            running.gate.fire()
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
        let waiting = Set(queue)
        queue.removeAll()
        let cancelled = uploads.filter { waiting.contains($0.id) }
        let titles = cancelled.map(\.title)
        let base = sessionContext()
        for job in cancelled {
            discardUpload(job, base: base)
        }
        uploads.removeAll { waiting.contains($0.id) }
        for id in waiting { runTokens[id] = nil }
        if !titles.isEmpty {
            log("已取消 \(titles.count) 个等待中的任务")
        }
        ensureDrain()
    }

    func delete(_ photo: CloudPhoto) async throws {
        guard let context = sessionContext() else { throw APIError.badURL }
        try await client.delete(photoID: photo.id, base: context)
        photos.removeAll { $0.id == photo.id }
        total = max(0, total - 1)
        if photo.kind == .live { liveCount = max(0, liveCount - 1) }
        thumbnails.remove(photo.id)
        MediaCache.remove(photo.id)
    }

    func file(_ photo: CloudPhoto, role: MediaRole, progress: @escaping (Double) -> Void) async throws -> URL {
        let key = "\(photo.id)#\(role.rawValue)"
        if let existing = fileTasks[key] {
            return try await existing.value
        }
        let task = Task<URL, Error> {
            do {
                let url = try await self.performDownload(photo, role: role, progress: progress)
                await MainActor.run { self.fileTasks[key] = nil }
                return url
            } catch {
                await MainActor.run { self.fileTasks[key] = nil }
                throw error
            }
        }
        fileTasks[key] = task
        return try await task.value
    }

    func saveToLibrary(_ photo: CloudPhoto, progress: @escaping (Double) -> Void) async throws {
        switch photo.kind {
        case .image:
            let image = try await file(photo, role: .image, progress: progress)
            try await PhotoArchive.save(
                imageURL: image,
                imageName: photo.imageFilename,
                videoURL: nil,
                videoName: nil,
                kind: .image
            )
        case .live:
            let image = try await file(photo, role: .image) { progress($0 * 0.45) }
            let video = try await file(photo, role: .video) { progress(0.45 + $0 * 0.45) }
            progress(0.95)
            try await PhotoArchive.save(
                imageURL: image,
                imageName: photo.imageFilename,
                videoURL: video,
                videoName: photo.videoFilename,
                kind: .live
            )
        case .video:
            let video = try await file(photo, role: .video, progress: progress)
            try await PhotoArchive.save(
                imageURL: nil,
                imageName: nil,
                videoURL: video,
                videoName: photo.videoFilename,
                kind: .video
            )
        }
    }

    func cacheSizeText() -> String {
        MediaCache.byteCount().fileSizeText
    }

    func clearCache() {
        MediaCache.clear()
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
                photos = page.items
                banner = nil
                nextBefore = page.nextBefore
            } else {
                let existing = Set(photos.map(\.id))
                let fresh = page.items.filter { !existing.contains($0.id) }
                if fresh.isEmpty {
                    nextBefore = nil
                } else {
                    photos.append(contentsOf: fresh)
                    nextBefore = page.nextBefore
                }
            }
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

    private func performDownload(_ photo: CloudPhoto, role: MediaRole, progress: @escaping (Double) -> Void) async throws -> URL {
        guard let context = sessionContext() else { throw APIError.badURL }
        let destination = MediaCache.file(id: photo.id, name: role.filename(for: photo))
        return try await client.download(
            url: context.appending(path: "v1/photos/\(photo.id)/\(role.pathComponent)"),
            to: destination
        ) { value in
            Task { @MainActor in
                progress(value)
            }
        }
    }

    private func ensureDrain() {
        reconcileQueue()
        fillSlots()
    }

    private func reconcileQueue() {
        let queued = Set(queue)
        let running = Set(inflight.keys)
        for job in uploads where job.error == nil && job.phase == "等待上传" && !running.contains(job.id) && !queued.contains(job.id) {
            queue.append(job.id)
        }
    }

    private func fillSlots() {
        if backgroundGate.yielded {
            if inflight.isEmpty {
                draining = false
                endBackgroundWindow()
            }
            return
        }
        while sending.count < uploadConcurrency, !queue.isEmpty {
            let id = queue.removeFirst()
            guard uploads.contains(where: { $0.id == id && $0.error == nil }) else { continue }
            launch(id)
        }
        if inflight.isEmpty {
            draining = false
            endBackgroundWindow()
            reconcileQueue()
            guard !queue.isEmpty else { return }
            fillSlots()
            return
        }
        draining = true
        beginBackgroundWindow()
    }

    private func launch(_ jobID: UUID) {
        tokenSeed += 1
        let token = tokenSeed
        runTokens[jobID] = token
        let gate = UploadResumeGate()
        let task = Task { @MainActor in
            await self.uploadOne(jobID, token: token)
            gate.fire()
        }
        inflight[jobID] = InflightWork(id: jobID, task: task, gate: gate)
        sending.insert(jobID)
        ensureSpeedTick()
        gate.arm { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.sending.remove(jobID)
                if self.inflight[jobID]?.task == task {
                    self.inflight[jobID] = nil
                }
                self.fillSlots()
            }
        }
    }

    private func uploadOne(_ jobID: UUID, token: Int) async {
        guard runTokens[jobID] == token, uploads.contains(where: { $0.id == jobID }) else { return }
        guard phase == .library, let context = sessionContext() else {
            failUpload(jobID, token: token, "还没有连上电脑")
            return
        }
        let identifier = uploads.first(where: { $0.id == jobID })?.localIdentifier ?? ""
        do {
            try Task.checkCancellation()
            if backgroundGate.yielded {
                requeue(jobID, token: token)
                return
            }
            let exported = try await preparedExport(jobID: jobID, token: token, identifier: identifier)
            try Task.checkCancellation()
            guard runTokens[jobID] == token, phase == .library else { return }
            let photo: CloudPhoto
            if let existing = try await client.storedCopy(of: exported, base: context) {
                photo = existing
            } else {
                try Task.checkCancellation()
                guard runTokens[jobID] == token, phase == .library else { return }
                photo = try await sendParts(jobID: jobID, token: token, bundle: exported, base: context)
            }
            try Task.checkCancellation()
            guard runTokens[jobID] == token, self.phase == .library else { return }
            if photo.deduped {
                updateUpload(jobID, token: token, phase: "已在云册", progress: 1)
                try? await Task.sleep(for: .seconds(0.4))
            } else {
                log("\(self.jobTitle(jobID))：上传完成")
            }
            clearSpeed(jobID)
            let session = uploads.first(where: { $0.id == jobID })?.uploadSession
            try? FileManager.default.removeItem(at: exported.directory)
            if let session {
                Task { await self.client.deleteUpload(id: session, base: context) }
            }
            uploads.removeAll { $0.id == jobID }
            runTokens[jobID] = nil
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
        if let path = uploads.first(where: { $0.id == jobID })?.exportDirectory {
            let directory = URL(fileURLWithPath: path, isDirectory: true)
            if let saved = loadExport(at: directory) {
                return saved
            }
            try? FileManager.default.removeItem(at: directory)
        }
        updateUpload(jobID, token: token, phase: "正在读取原文件", progress: 0.02)
        let exported = try await PhotoArchive.export(localIdentifier: identifier) { phase, value in
            self.updateUpload(jobID, token: token, phase: phase, progress: value * 0.7)
        }
        guard runTokens[jobID] == token else {
            try? FileManager.default.removeItem(at: exported.directory)
            throw CancellationError()
        }
        storeExport(exported)
        if let index = uploads.firstIndex(where: { $0.id == jobID }) {
            uploads[index].exportDirectory = exported.directory.path
        }
        return exported
    }

    private func sendParts(jobID: UUID, token: Int, bundle: ExportBundle, base: URL) async throws -> CloudPhoto {
        var session = uploads.first(where: { $0.id == jobID })?.uploadSession
        if session == nil {
            session = UUID().uuidString
            if let index = uploads.firstIndex(where: { $0.id == jobID }) {
                uploads[index].uploadSession = session
            }
        }
        guard var session else { throw CancellationError() }
        var restarted = false
        while true {
            do {
                return try await client.uploadParts(session: session, bundle: bundle, base: base) { sent, expected, committed in
                    // 进度和重连后的断点按产生顺序更新，避免旧进度盖过新断点。
                    DispatchQueue.main.async {
                        self.noteBytes(jobID, token: token, sent: sent, expected: expected, committed: committed)
                    }
                } trace: { message in
                    Task { @MainActor in
                        guard self.runTokens[jobID] == token else { return }
                        self.log("\(self.jobTitle(jobID))：\(message)")
                    }
                }
            } catch is UploadSessionMismatch {
                if restarted {
                    throw APIError.server(status: 409, message: "长度和已有会话不一致")
                }
                restarted = true
                let previous = session
                session = UUID().uuidString
                if let index = uploads.firstIndex(where: { $0.id == jobID }), runTokens[jobID] == token {
                    uploads[index].uploadSession = session
                }
                Task { await self.client.deleteUpload(id: previous, base: base) }
            }
        }
    }

    private func discardUpload(_ job: UploadJob, base: URL?) {
        if let path = job.exportDirectory {
            try? FileManager.default.removeItem(atPath: path)
        }
        guard let session = job.uploadSession, let base else { return }
        Task { await self.client.deleteUpload(id: session, base: base) }
    }

    private func storeExport(_ bundle: ExportBundle) {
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

    private func loadExport(at directory: URL) -> ExportBundle? {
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

    private func noteBytes(_ id: UUID, token: Int, sent: Int64, expected: Int64, committed: Bool) {
        guard runTokens[id] == token, let index = uploads.firstIndex(where: { $0.id == id }) else { return }
        guard sending.contains(id), uploads[index].error == nil else { return }
        if committed && expected > 0 && sent >= expected {
            beginConfirming(id, index: index, sent: sent, expected: expected)
            return
        }
        // 断点可能落后于系统发送计数。保留旧峰值会让重传期间的每秒速率一直为零。
        if speedMarks[id] == nil || sent < uploads[index].bytesSent {
            speedMarks[id] = (Date(), sent)
            uploads[index].speedBytes = 0
            uploads[index].speedText = ""
        }
        let fraction = expected > 0 ? min(max(Double(sent) / Double(expected), 0), 1) : uploads[index].progress
        uploads[index].bytesSent = sent
        uploads[index].bytesExpected = max(expected, 0)
        uploads[index].phase = "正在上传"
        uploads[index].progress = fraction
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
            guard let index = uploads.firstIndex(where: { $0.id == id }),
                  uploads[index].phase == "正在上传" else { continue }
            let sent = uploads[index].bytesSent
            guard let mark = speedMarks[id] else {
                speedMarks[id] = (now, sent)
                continue
            }
            let elapsed = now.timeIntervalSince(mark.time)
            guard elapsed >= 0.9 else { continue }
            let delta = sent - mark.bytes
            let rate = delta > 0 ? Double(delta) / elapsed : 0
            uploads[index].speedBytes = rate
            uploads[index].speedText = YunCeFormat.speed(rate)
            speedMarks[id] = (now, sent)
        }
    }

    private func beginConfirming(_ id: UUID, index: Int, sent: Int64, expected: Int64) {
        uploads[index].bytesSent = sent
        uploads[index].bytesExpected = max(expected, 0)
        uploads[index].progress = 1
        uploads[index].speedText = ""
        uploads[index].speedBytes = 0
        speedMarks[id] = nil
        let already = uploads[index].phase == "正在确认"
        uploads[index].phase = "正在确认"
        let freed = sending.remove(id) != nil
        if !already {
            log("\(uploads[index].title)：正在确认")
        }
        if freed {
            fillSlots()
        }
    }

    private func clearSpeed(_ id: UUID) {
        speedMarks[id] = nil
    }

    private func jobTitle(_ id: UUID) -> String {
        uploads.first(where: { $0.id == id })?.title ?? "照片"
    }

    private func cancelInflight() {
        let works = Array(inflight.values)
        inflight.removeAll()
        sending.removeAll()
        stopSpeedTick()
        for work in works {
            work.task.cancel()
            work.gate.fire()
        }
    }

    private func place(_ photo: CloudPhoto) {
        if !photo.deduped {
            total += 1
            if photo.kind == .live { liveCount += 1 }
        }
        guard filter == .all || filter.rawValue == photo.kind.rawValue else { return }
        guard !photos.contains(where: { $0.id == photo.id }) else { return }
        if let oldest = photos.last?.displayDate, photo.displayDate < oldest, nextBefore != nil {
            return
        }
        let index = photos.firstIndex { $0.displayDate < photo.displayDate } ?? photos.endIndex
        photos.insert(photo, at: index)
    }

    private func updateUpload(_ id: UUID, token: Int, phase: String, progress: Double) {
        guard runTokens[id] == token, let index = uploads.firstIndex(where: { $0.id == id }) else { return }
        let previous = uploads[index].phase
        uploads[index].phase = phase
        uploads[index].progress = min(max(progress, 0), 1)
        if previous != phase {
            log("\(uploads[index].title)：\(phase)")
        }
    }

    private func failUpload(_ id: UUID, token: Int, _ message: String) {
        guard runTokens[id] == token, let index = uploads.firstIndex(where: { $0.id == id }) else { return }
        uploads[index].phase = "上传失败"
        uploads[index].error = message
        uploads[index].speedText = ""
        log("\(uploads[index].title)：失败，\(message)")
    }

    private func log(_ message: String) {
        logs.append(UploadLogLine(time: Date(), message: message))
        if logs.count > 800 {
            logs.removeFirst(logs.count - 800)
        }
    }

    private var hasPendingUpload: Bool {
        if !inflight.isEmpty || !queue.isEmpty { return true }
        return uploads.contains { $0.error == nil && ($0.phase == "等待上传" || $0.phase == "正在上传" || $0.phase == "正在读取原文件" || $0.phase == "正在核对" || $0.phase == "正在确认") }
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
        guard runTokens[id] == token, let index = uploads.firstIndex(where: { $0.id == id }) else { return }
        sending.remove(id)
        uploads[index].phase = "等待上传"
        uploads[index].error = nil
        uploads[index].speedText = ""
        uploads[index].speedBytes = 0
        if !queue.contains(id) {
            queue.insert(id, at: 0)
        }
        log("\(uploads[index].title)：回到前台后继续")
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
        guard let remote = remoteURL(photo, role: .video) else { return nil }
        cacheVideo(photo)
        return remote
    }

    func cacheVideo(_ photo: CloudPhoto) {
        Task {
            try? await file(photo, role: .video) { _ in }
        }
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
    var id: UUID
    var task: Task<Void, Never>
    var gate: UploadResumeGate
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

private final class UploadResumeGate: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    private var resume: (() -> Void)?

    func arm(_ resume: @escaping () -> Void) {
        lock.lock()
        if fired {
            lock.unlock()
            resume()
            return
        }
        self.resume = resume
        lock.unlock()
    }

    func fire() {
        lock.lock()
        let resume = self.resume
        fired = true
        self.resume = nil
        lock.unlock()
        resume?()
    }
}
